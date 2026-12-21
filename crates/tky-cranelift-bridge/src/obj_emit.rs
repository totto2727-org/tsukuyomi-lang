use cranelift_codegen::binemit::Reloc;
use cranelift_codegen::ir::{ExternalName, UserExternalName, UserExternalNameRef};
use cranelift_codegen::isa::OwnedTargetIsa;
use cranelift_codegen::{CompiledCode, FinalizedRelocTarget};
use object::write::{Object, Relocation, StandardSection, Symbol, SymbolId, SymbolSection};
use object::{
    Architecture, BinaryFormat, Endianness, RelocationEncoding, RelocationFlags, RelocationKind,
    SymbolFlags, SymbolKind, SymbolScope,
};
use std::collections::BTreeMap;
use target_lexicon::{
    Architecture as LexArch, BinaryFormat as LexFormat, Endianness as LexEndian, Triple,
};

pub struct NativeObjectEmitter {
    obj: Object<'static>,
    binary_format: BinaryFormat,
    arch: Architecture,
    symbols: BTreeMap<String, SymbolId>,
    strings: BTreeMap<String, (u32, String)>,
    next_str_id: u32,
}

impl NativeObjectEmitter {
    pub fn new(triple: &Triple) -> Result<Self, String> {
        let binary_format = match triple.binary_format {
            LexFormat::Macho => BinaryFormat::MachO,
            LexFormat::Elf => BinaryFormat::Elf,
            LexFormat::Coff => BinaryFormat::Coff,
            other => return Err(format!("unsupported object binary format: {:?}", other)),
        };
        let arch = match triple.architecture {
            LexArch::Aarch64(_) => Architecture::Aarch64,
            LexArch::X86_64 => Architecture::X86_64,
            other => return Err(format!("unsupported target architecture: {:?}", other)),
        };
        let endian = match triple.endianness() {
            Ok(LexEndian::Little) => Endianness::Little,
            Ok(LexEndian::Big) => Endianness::Big,
            Err(()) => return Err("could not determine target endianness".to_string()),
        };

        let obj = Object::new(binary_format, arch, endian);
        Ok(Self {
            obj,
            binary_format,
            arch,
            symbols: BTreeMap::new(),
            strings: BTreeMap::new(),
            next_str_id: 0,
        })
    }

    pub fn intern_string(&mut self, value: &str) -> (u32, String) {
        if let Some(existing) = self.strings.get(value) {
            return existing.clone();
        }
        let id = self.next_str_id;
        self.next_str_id += 1;
        let sym_name = format!("tky_ro_str_{}", id);
        let section = self.obj.section_id(StandardSection::ReadOnlyData);
        let mut bytes = value.as_bytes().to_vec();
        bytes.push(0);
        let offset = self.obj.append_section_data(section, &bytes, 1);
        let sym_id = self.obj.add_symbol(Symbol {
            name: sym_name.as_bytes().to_vec(),
            value: offset,
            size: bytes.len() as u64,
            kind: SymbolKind::Data,
            scope: SymbolScope::Compilation,
            weak: false,
            section: SymbolSection::Section(section),
            flags: SymbolFlags::None,
        });
        self.symbols.insert(sym_name.clone(), sym_id);
        self.strings
            .insert(value.to_string(), (id, sym_name.clone()));
        (id, sym_name)
    }

    fn get_or_declare_external(&mut self, name: &str) -> SymbolId {
        if let Some(&id) = self.symbols.get(name) {
            return id;
        }
        let id = self.obj.add_symbol(Symbol {
            name: name.as_bytes().to_vec(),
            value: 0,
            size: 0,
            kind: SymbolKind::Text,
            scope: SymbolScope::Unknown,
            weak: false,
            section: SymbolSection::Undefined,
            flags: SymbolFlags::None,
        });
        self.symbols.insert(name.to_string(), id);
        id
    }

    pub fn define_function(
        &mut self,
        name: &str,
        user_named_funcs: &BTreeMap<UserExternalNameRef, UserExternalName>,
        compiled: &CompiledCode,
        user_symbols: &BTreeMap<(u32, u32), String>,
        isa: &OwnedTargetIsa,
    ) -> Result<(), String> {
        let section = self.obj.section_id(StandardSection::Text);
        let code = compiled.code_buffer();
        let align = u64::from(isa.function_alignment().preferred).max(4);
        let func_offset = self.obj.append_section_data(section, code, align);

        if let Some(&existing_id) = self.symbols.get(name) {
            let sym = self.obj.symbol_mut(existing_id);
            sym.section = SymbolSection::Section(section);
            sym.value = func_offset;
            sym.size = code.len() as u64;
            sym.kind = SymbolKind::Text;
            sym.scope = SymbolScope::Linkage;
        } else {
            let sym_id = self.obj.add_symbol(Symbol {
                name: name.as_bytes().to_vec(),
                value: func_offset,
                size: code.len() as u64,
                kind: SymbolKind::Text,
                scope: SymbolScope::Linkage,
                weak: false,
                section: SymbolSection::Section(section),
                flags: SymbolFlags::None,
            });
            self.symbols.insert(name.to_string(), sym_id);
        }

        for reloc in compiled.buffer.relocs() {
            let target_name = match &reloc.target {
                FinalizedRelocTarget::ExternalName(ExternalName::User(user_ref)) => {
                    let ext = user_named_funcs
                        .get(user_ref)
                        .ok_or_else(|| format!("missing user external name ref {:?}", user_ref))?;
                    user_symbols
                        .get(&(ext.namespace, ext.index))
                        .cloned()
                        .ok_or_else(|| {
                            format!(
                                "unresolved user symbol ({}, {}) in function {}",
                                ext.namespace, ext.index, name
                            )
                        })?
                }
                FinalizedRelocTarget::ExternalName(ExternalName::LibCall(lc)) => lc.to_string(),
                FinalizedRelocTarget::Func(_) => {
                    return Err(format!("unexpected Func reloc target in {}", name));
                }
                other => {
                    return Err(format!("unsupported reloc target {:?} in {}", other, name));
                }
            };

            let sym_id = self.get_or_declare_external(&target_name);
            let (flags, addend) =
                map_reloc(self.binary_format, self.arch, reloc.kind, reloc.addend)?;
            self.obj
                .add_relocation(
                    section,
                    Relocation {
                        offset: func_offset + u64::from(reloc.offset),
                        symbol: sym_id,
                        addend,
                        flags,
                    },
                )
                .map_err(|e| format!("failed to add relocation in {}: {}", name, e))?;
        }

        Ok(())
    }

    pub fn finish(self) -> Result<Vec<u8>, String> {
        self.obj
            .write()
            .map_err(|e| format!("failed to emit native object file: {}", e))
    }
}

fn map_reloc(
    format: BinaryFormat,
    arch: Architecture,
    kind: Reloc,
    addend: i64,
) -> Result<(RelocationFlags, i64), String> {
    match (format, arch, kind) {
        // ---- Mach-O AArch64 (Apple Silicon) ----
        (BinaryFormat::MachO, Architecture::Aarch64, Reloc::Arm64Call) => Ok((
            RelocationFlags::Generic {
                kind: RelocationKind::Relative,
                encoding: RelocationEncoding::AArch64Call,
                size: 26,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::Aarch64, Reloc::Aarch64AdrPrelPgHi21) => Ok((
            RelocationFlags::MachO {
                r_type: object::macho::ARM64_RELOC_PAGE21,
                r_pcrel: true,
                r_length: 2,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::Aarch64, Reloc::Aarch64AddAbsLo12Nc) => Ok((
            RelocationFlags::MachO {
                r_type: object::macho::ARM64_RELOC_PAGEOFF12,
                r_pcrel: false,
                r_length: 2,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::Aarch64, Reloc::Aarch64AdrGotPage21) => Ok((
            RelocationFlags::MachO {
                r_type: object::macho::ARM64_RELOC_GOT_LOAD_PAGE21,
                r_pcrel: true,
                r_length: 2,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::Aarch64, Reloc::Aarch64Ld64GotLo12Nc) => Ok((
            RelocationFlags::MachO {
                r_type: object::macho::ARM64_RELOC_GOT_LOAD_PAGEOFF12,
                r_pcrel: false,
                r_length: 2,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::Aarch64, Reloc::Abs8) => Ok((
            RelocationFlags::Generic {
                kind: RelocationKind::Absolute,
                encoding: RelocationEncoding::Generic,
                size: 64,
            },
            addend,
        )),

        // ---- Mach-O x86_64 ----
        (BinaryFormat::MachO, Architecture::X86_64, Reloc::X86CallPCRel4) => Ok((
            RelocationFlags::Generic {
                kind: RelocationKind::Relative,
                encoding: RelocationEncoding::X86Branch,
                size: 32,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::X86_64, Reloc::X86PCRel4) => Ok((
            RelocationFlags::Generic {
                kind: RelocationKind::Relative,
                encoding: RelocationEncoding::X86RipRelative,
                size: 32,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::X86_64, Reloc::X86GOTPCRel4) => Ok((
            RelocationFlags::Generic {
                kind: RelocationKind::GotRelative,
                encoding: RelocationEncoding::X86RipRelativeMovq,
                size: 32,
            },
            addend,
        )),
        (BinaryFormat::MachO, Architecture::X86_64, Reloc::Abs8) => Ok((
            RelocationFlags::Generic {
                kind: RelocationKind::Absolute,
                encoding: RelocationEncoding::Generic,
                size: 64,
            },
            addend,
        )),

        // ---- ELF x86_64 ----
        (BinaryFormat::Elf, Architecture::X86_64, Reloc::X86CallPCRel4 | Reloc::X86CallPLTRel4) => {
            Ok((
                RelocationFlags::Elf {
                    r_type: object::elf::R_X86_64_PLT32,
                },
                addend,
            ))
        }
        (BinaryFormat::Elf, Architecture::X86_64, Reloc::X86PCRel4) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_X86_64_PC32,
            },
            addend,
        )),
        (BinaryFormat::Elf, Architecture::X86_64, Reloc::X86GOTPCRel4) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_X86_64_GOTPCREL,
            },
            addend,
        )),
        (BinaryFormat::Elf, Architecture::X86_64, Reloc::Abs8) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_X86_64_64,
            },
            addend,
        )),

        // ---- ELF AArch64 ----
        (BinaryFormat::Elf, Architecture::Aarch64, Reloc::Arm64Call) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_AARCH64_CALL26,
            },
            addend,
        )),
        (BinaryFormat::Elf, Architecture::Aarch64, Reloc::Aarch64AdrPrelPgHi21) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_AARCH64_ADR_PREL_PG_HI21,
            },
            addend,
        )),
        (BinaryFormat::Elf, Architecture::Aarch64, Reloc::Aarch64AddAbsLo12Nc) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_AARCH64_ADD_ABS_LO12_NC,
            },
            addend,
        )),
        (BinaryFormat::Elf, Architecture::Aarch64, Reloc::Aarch64AdrGotPage21) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_AARCH64_ADR_GOT_PAGE,
            },
            addend,
        )),
        (BinaryFormat::Elf, Architecture::Aarch64, Reloc::Aarch64Ld64GotLo12Nc) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_AARCH64_LD64_GOT_LO12_NC,
            },
            addend,
        )),
        (BinaryFormat::Elf, Architecture::Aarch64, Reloc::Abs8) => Ok((
            RelocationFlags::Elf {
                r_type: object::elf::R_AARCH64_ABS64,
            },
            addend,
        )),

        other => Err(format!("unsupported Cranelift relocation: {:?}", other)),
    }
}

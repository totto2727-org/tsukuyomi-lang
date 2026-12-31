// Thin C++ helper exporting LLVM 23 ThinLTO bitcode emission with module summary.
// Linked directly against llvmPackages_23.libllvm.lib so in-process ThinLTO .bc
// matches `opt --thinlto-bc` byte-for-feature across Mach-O, ELF, and Wasm32.

#include <llvm-c/Core.h>
#include <llvm/Analysis/ModuleSummaryAnalysis.h>
#include <llvm/Analysis/ProfileSummaryInfo.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/IR/Module.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Transforms/Utils/AssignGUID.h>

#include <cstdlib>
#include <cstring>
#include <string>
#include <system_error>

static char *dup_cstr(const std::string &s) {
    char *buf = static_cast<char *>(std::malloc(s.size() + 1));
    if (!buf) return nullptr;
    std::memcpy(buf, s.data(), s.size() + 1);
    return buf;
}

extern "C" int tky_llvm_write_thinlto_bc(
    LLVMModuleRef mod_ref,
    const char *out_path,
    char **out_err
) {
    if (out_err) *out_err = nullptr;
    if (!mod_ref || !out_path || out_path[0] == '\0') {
        if (out_err) *out_err = dup_cstr("invalid module or output path");
        return -1;
    }

    llvm::Module *M = llvm::unwrap(mod_ref);
    if (!M->getModuleFlag("EnableSplitLTOUnit")) {
        M->addModuleFlag(llvm::Module::Error, "EnableSplitLTOUnit", 0u);
    }

    std::error_code ec;
    llvm::raw_fd_ostream os(out_path, ec, llvm::sys::fs::OF_None);
    if (ec) {
        if (out_err) *out_err = dup_cstr("failed to open ThinLTO bitcode output: " + ec.message());
        return -1;
    }

    if (M->getSourceFileName().empty()) {
        M->setSourceFileName(M->getModuleIdentifier());
    }
    llvm::AssignGUIDPass::runOnModule(*M);

    llvm::ProfileSummaryInfo psi(*M);
    llvm::ModuleSummaryIndex index = llvm::buildModuleSummaryIndex(*M, nullptr, &psi);
    llvm::WriteBitcodeToFile(
        *M,
        os,
        /*ShouldPreserveUseListOrder=*/false,
        &index,
        /*GenerateHash=*/true
    );
    os.flush();
    if (os.has_error()) {
        std::string msg = "failed to write ThinLTO bitcode: " + os.error().message();
        os.clear_error();
        if (out_err) *out_err = dup_cstr(msg);
        return -1;
    }
    return 0;
}

extern "C" void tky_llvm_free_error(char *msg) {
    std::free(msg);
}

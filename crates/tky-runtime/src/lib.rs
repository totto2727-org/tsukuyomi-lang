use std::path::PathBuf;

pub fn runtime_include_dir() -> PathBuf {
    PathBuf::from(env!("TKY_RT_INCLUDE_DIR"))
}

pub fn runtime_lib_path() -> PathBuf {
    PathBuf::from(env!("TKY_RT_LIB_PATH"))
}

extern "C" {
    pub fn tky_live_allocations() -> i64;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn runtime_archive_built_and_zero_initial_allocs() {
        assert!(runtime_include_dir().join("tky_rt.h").is_file());
        assert!(runtime_lib_path().is_file());
        unsafe {
            assert_eq!(tky_live_allocations(), 0);
        }
    }
}

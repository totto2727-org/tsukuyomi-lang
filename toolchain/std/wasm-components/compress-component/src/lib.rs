pub mod codec;

#[cfg(target_arch = "wasm32")]
mod wit_export {
    use crate::codec;

    wit_bindgen::generate!({
        path: "../../compress/compress.wit",
        world: "compress-provider",
    });

    use exports::tsukuyomi::compress::codec::Guest;
    use exports::tsukuyomi::compress::types::{Algorithm, CompressError, ErrorKind};

    fn map_algorithm(alg: Algorithm) -> codec::Algorithm {
        match alg {
            Algorithm::Gzip => codec::Algorithm::Gzip,
            Algorithm::Deflate => codec::Algorithm::Deflate,
            Algorithm::DeflateRaw => codec::Algorithm::DeflateRaw,
            Algorithm::Zstd => codec::Algorithm::Zstd,
            Algorithm::Brotli => codec::Algorithm::Brotli,
        }
    }

    fn map_error(err: codec::CompressError) -> CompressError {
        let kind = match err.kind() {
            codec::ErrorKind::UnexpectedEof => ErrorKind::UnexpectedEof,
            codec::ErrorKind::InvalidMagic => ErrorKind::InvalidMagic,
            codec::ErrorKind::InvalidHeader => ErrorKind::InvalidHeader,
            codec::ErrorKind::ChecksumMismatch => ErrorKind::ChecksumMismatch,
            codec::ErrorKind::LengthMismatch => ErrorKind::LengthMismatch,
            codec::ErrorKind::LimitExceeded => ErrorKind::LimitExceeded,
            codec::ErrorKind::UnsupportedAlgorithm => ErrorKind::UnsupportedAlgorithm,
            codec::ErrorKind::CorruptStream => ErrorKind::CorruptStream,
            codec::ErrorKind::BackendFailure => ErrorKind::BackendFailure,
            codec::ErrorKind::InvalidLevel => ErrorKind::UnsupportedAlgorithm,
        };
        CompressError {
            kind,
            message: err.message().to_string(),
        }
    }

    struct Component;

    impl Guest for Component {
        fn compress(alg: Algorithm, input: Vec<u8>) -> Result<Vec<u8>, CompressError> {
            codec::compress(map_algorithm(alg), &input).map_err(map_error)
        }

        fn decompress(
            alg: Algorithm,
            input: Vec<u8>,
            max_bytes: u64,
        ) -> Result<Vec<u8>, CompressError> {
            codec::decompress(map_algorithm(alg), &input, max_bytes).map_err(map_error)
        }
    }

    export!(Component);
}

use std::{fs, io::Cursor, path::PathBuf};

use base64::{engine::general_purpose::STANDARD, Engine};
use image::{imageops::FilterType::Lanczos3, ImageFormat};

fn main() {
    let source = "../../../frontend/src/assets/icon_authenticator_full.png";
    println!("cargo:rerun-if-changed={source}");
    let out = PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    let icon = image::open(source)
        .expect("read IC Authenticator icon")
        .resize_exact(256, 256, Lanczos3);
    icon.save(out.join("authenticator.png"))
        .expect("encode window icon");

    // The loopback listener closes after the callback, so the page must be self-contained.
    let mut png = Cursor::new(Vec::new());
    icon.resize_exact(96, 96, Lanczos3)
        .write_to(&mut png, ImageFormat::Png)
        .expect("encode browser icon");
    fs::write(
        out.join("browser-icon.b64"),
        STANDARD.encode(png.into_inner()),
    )
    .expect("embed browser icon");

    #[cfg(windows)]
    {
        let path = out.join("authenticator.ico");
        icon.save(&path).expect("encode Windows icon");
        winresource::WindowsResource::new()
            .set_icon(path.to_str().expect("UTF-8 icon path"))
            .compile()
            .expect("compile IC Authenticator Windows resources");
    }
}

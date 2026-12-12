use resvg::{tiny_skia, usvg};
use std::io::{self, Read, Write};
use std::sync::{Arc, Mutex};

const MAX_SVG_BYTES: usize = 4 * 1024 * 1024;
const MAX_EMBEDDED_PIXELS: usize = 16 * 1024 * 1024;
const MAX_RASTER_SIDE: f32 = 3840.0;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut source = String::new();
    io::stdin()
        .take((MAX_SVG_BYTES + 1) as u64)
        .read_to_string(&mut source)?;
    if source.len() > MAX_SVG_BYTES {
        return Err("SVG exceeds the import limit".into());
    }
    io::stdout().write_all(&rasterize(&source)?)?;
    Ok(())
}

// Adapted from LumaPaint's crates/lumapaint-renderer/src/vector.rs
// (rasterize_svg_reference) and vector/parsed_text.rs (image_href_resolver).
fn rasterize(source: &str) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let embedded_pixels = Arc::new(Mutex::new(0usize));
    let mut options = usvg::Options {
        image_href_resolver: usvg::ImageHrefResolver {
            resolve_string: Box::new(|_, _| None),
            resolve_data: Box::new(move |_, data, _| {
                let kind = imagesize::image_type(&data).ok()?;
                if !matches!(kind, imagesize::ImageType::Png | imagesize::ImageType::Jpeg) {
                    return None;
                }
                let size = imagesize::blob_size(&data).ok()?;
                let mut total = embedded_pixels.lock().ok()?;
                let used = total.checked_add(size.width.checked_mul(size.height)?)?;
                if used > MAX_EMBEDDED_PIXELS || size.width > 8192 || size.height > 8192 {
                    return None;
                }
                *total = used;
                match kind {
                    imagesize::ImageType::Png => Some(usvg::ImageKind::PNG(data)),
                    imagesize::ImageType::Jpeg => Some(usvg::ImageKind::JPEG(data)),
                    _ => None,
                }
            }),
        },
        ..Default::default()
    };
    options.fontdb_mut().load_system_fonts();
    let tree = usvg::Tree::from_str(source, &options)?;
    let size = tree.size();
    let scale = MAX_RASTER_SIDE / size.width().max(size.height());
    let width = (size.width() * scale).ceil().clamp(1.0, MAX_RASTER_SIDE) as u32;
    let height = (size.height() * scale).ceil().clamp(1.0, MAX_RASTER_SIDE) as u32;
    let scale = (width as f32 / size.width()).min(height as f32 / size.height());
    let x = (width as f32 - size.width() * scale) * 0.5;
    let y = (height as f32 - size.height() * scale) * 0.5;
    let mut pixmap = tiny_skia::Pixmap::new(width, height).ok_or("SVG raster allocation failed")?;
    resvg::render(
        &tree,
        tiny_skia::Transform::from_row(scale, 0., 0., scale, x, y),
        &mut pixmap.as_mut(),
    );
    Ok(pixmap.encode_png()?)
}

//! Recover small changes when the compositor reports a whole frame.
//! The existing synchronous copy owns the shared scratch buffer until
//! Metal completes. No extra command buffer, CPU scan or guest fence.
use super::*;

pub(super) struct Repair {
    pipeline: Retained<ProtocolObject<dyn MTLComputePipelineState>>,
    bounds: Retained<ProtocolObject<dyn MTLBuffer>>,
}

impl Repair {
    pub(super) fn new(device: &ProtocolObject<dyn MTLDevice>) -> Option<Self> {
        let source = NSString::from_str(include_str!("damage.metal"));
        let lib = device
            .newLibraryWithSource_options_error(&source, None)
            .map_err(|e| log::warn!("damage: {e}"))
            .ok()?;
        let f = lib.newFunctionWithName(&NSString::from_str("repair"))?;
        let pipeline = device
            .newComputePipelineStateWithFunction_error(&f)
            .map_err(|e| log::warn!("damage: {e}"))
            .ok()?;
        if pipeline.threadExecutionWidth() != 32 {
            return None;
        }
        let bounds = device.newBufferWithLength_options(16, MTLResourceOptions::StorageModeShared)?;
        Some(Self { pipeline, bounds })
    }

    pub(super) fn encode(
        &self,
        enc: &ProtocolObject<dyn MTLComputeCommandEncoder>,
        src: &Texture,
        previous: &Texture,
        dst: &Texture,
        stale: Region,
    ) {
        let rect = [stale.x0, stale.y0, stale.x1, stale.y1];
        let opaque = u32::from(src.pixelFormat() == MTLPixelFormat::RGBA8Unorm);
        enc.setComputePipelineState(&self.pipeline);
        // SAFETY: all three textures cover this mode. The buffer is four
        // aligned words, idle until commit. Metal copies both constants.
        unsafe {
            self.bounds
                .contents()
                .cast::<[u32; 4]>()
                .as_ptr()
                .write([u32::MAX, u32::MAX, 0, 0]);
            enc.setTexture_atIndex(Some(src), 0);
            enc.setTexture_atIndex(Some(previous), 1);
            enc.setTexture_atIndex(Some(dst), 2);
            enc.setBuffer_offset_atIndex(Some(&self.bounds), 0, 0);
            enc.setBytes_length_atIndex(NonNull::from(&rect).cast(), size_of_val(&rect), 1);
            enc.setBytes_length_atIndex(NonNull::from(&opaque).cast(), size_of_val(&opaque), 2);
        }
        enc.dispatchThreadgroups_threadsPerThreadgroup(
            MTLSize {
                width: src.width().div_ceil(32),
                height: src.height().div_ceil(8),
                depth: 1,
            },
            MTLSize {
                width: 32,
                height: 1,
                depth: 1,
            },
        );
    }

    pub(super) fn read(&self) -> Region {
        // SAFETY: the command buffer has completed and storage is shared.
        let [x0, y0, x1, y1] = unsafe { self.bounds.contents().cast::<[u32; 4]>().as_ptr().read() };
        if x1 == 0 {
            return Region::full(0, 0);
        }
        Region { x0, y0, x1, y1 }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires a Metal device"]
    fn repair_rotating_surfaces() {
        // Odd edges exercise inactive SIMD lanes and a partially filled row group.
        const W: usize = 67;
        const H: usize = 19;
        const STRIDE: usize = 80;
        #[repr(align(16384))]
        struct Page([u32; 4096]);
        let mut page = Box::new(Page([0xff112233; 4096]));
        objc2::rc::autoreleasepool(|_| {
            let displays = Box::leak(Box::new(Displays::new(vec![]).unwrap()));
            let mut display = Display::new(displays, None, None).unwrap();
            assert!(display.repair.is_some());
            let format = krun::DISPLAY_FORMAT_B8G8R8A8_UNORM;
            let blob = krun_display_blob {
                resource_id: 1,
                format,
                width: W as u32,
                height: H as u32,
                stride: (STRIDE * 4) as u32,
                offset: 0,
                host_ptr: page.0.as_mut_ptr().cast(),
                size: 16384,
            };
            display.configure(0, W as u32, H as u32, format).unwrap();
            for frame in 0..40 {
                let (x, y) = if frame % 2 == 0 { (W - 1, H - 1) } else { (frame, 0) };
                let dirty = frame % 3 != 0;
                if dirty {
                    page.0[y * STRIDE + x] = 0xff120000 | frame as u32;
                }
                display.present_blob(0, &blob, None).unwrap();
                let s = display.scanout(0).unwrap();
                let changed = s.damage.back().unwrap().1;
                if frame > 0 {
                    assert_eq!(changed.is_empty(), !dirty);
                    if dirty {
                        assert!((changed.x0..changed.x1).contains(&(x as u32)));
                        assert!((changed.y0..changed.y1).contains(&(y as u32)));
                        assert!(changed.x1 <= W as u32 && changed.y1 <= H as u32);
                        assert!(changed.x1 - changed.x0 <= 32 && changed.y1 - changed.y0 <= 8);
                    }
                }
                let surface = &s.ring[s.last.unwrap()].surface;
                // SAFETY: compare every visible pixel of the completed, locked
                // surface, accounting for the different source and target strides.
                unsafe {
                    surface.lock(IOSurfaceLockOptions::empty(), std::ptr::null_mut());
                    for row in 0..H {
                        let ptr = surface
                            .base_address()
                            .as_ptr()
                            .cast::<u8>()
                            .add(row * surface.bytes_per_row());
                        assert_eq!(
                            std::slice::from_raw_parts(ptr.cast::<u32>(), W),
                            &page.0[row * STRIDE..row * STRIDE + W]
                        );
                    }
                    surface.unlock(IOSurfaceLockOptions::empty(), std::ptr::null_mut());
                }
            }
            page.0.fill(0xffabcdef);
            display.present_blob(0, &blob, None).unwrap();
            assert!(display.scanout(0).unwrap().copy_until.is_some());
            // A whole-frame repaint resumes ordinary copies until the next probe.
            display.present_blob(0, &blob, None).unwrap();
            assert_eq!(
                display.scanout(0).unwrap().damage.back().unwrap().1,
                Region::full(W as u32, H as u32)
            );
        });
    }
}

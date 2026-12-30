import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { camera } from '@kit.CameraKit';
import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';

export interface CameraFrame {
  sampledAt: number;
  jpeg: ArrayBuffer;
  pixels: Uint8Array;
  width: number;
  height: number;
  preview: image.PixelMap;
}

export class LabCamera {
  private input: camera.CameraInput | null = null;
  private session: camera.PhotoSession | null = null;
  private preview: camera.PreviewOutput | null = null;
  private photo: camera.PhotoOutput | null = null;
  private receiver: image.ImageReceiver | null = null;
  private timer: number = -1;
  private timeout: number = -1;
  private generation: number = 0;
  private sampledAt: number = 0;
  private capturing: boolean = false;
  private receiving: Promise<void> | null = null;
  private closing: Promise<void> | null = null;

  async start(context: common.UIAbilityContext, surfaceId: string, intervalMs: number,
    onFrame: (frame: CameraFrame) => void, onError: (message: string) => void): Promise<void> {
    await this.release();
    const token = ++this.generation;
    try {
      const result = await abilityAccessCtrl.createAtManager()
        .requestPermissionsFromUser(context, ['ohos.permission.CAMERA']);
      this.check(token);
      if (result.authResults[0] !== 0) {
        throw new Error('未获得摄像头权限，可以继续手动记录');
      }
      const manager = camera.getCameraManager(context);
      const devices = manager.getSupportedCameras();
      if (!devices.length) {
        throw new Error('设备没有可用摄像头');
      }
      const ordered = [
        ...devices.filter((item) => item.cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK),
        ...devices.filter((item) => item.cameraPosition !== camera.CameraPosition.CAMERA_POSITION_BACK)
      ];
      let device: camera.CameraDevice | undefined = undefined;
      let capability: camera.CameraOutputCapability | undefined = undefined;
      for (const candidate of ordered) {
        try {
          const supported = manager.getSupportedOutputCapability(candidate, camera.SceneMode.NORMAL_PHOTO);
          if (supported.previewProfiles.length && supported.photoProfiles.some((item) =>
            item.format === camera.CameraFormat.CAMERA_FORMAT_JPEG)) {
            device = candidate;
            capability = supported;
            break;
          }
        } catch (error) {
          // Try another camera if this device cannot provide a photo session.
        }
      }
      if (!device || !capability) {
        throw new Error('设备不支持所需的拍照和预览流');
      }
      const profiles = capability.photoProfiles.filter((item) => item.format === camera.CameraFormat.CAMERA_FORMAT_JPEG);
      profiles.sort((a, b) => a.size.width * a.size.height - b.size.width * b.size.height);
      const profile = profiles.find((item) => Math.abs(item.size.width / item.size.height - 4 / 3) < 0.05) || profiles[0];
      if (!profile || !capability.previewProfiles.length) {
        throw new Error('设备不支持所需的拍照和预览流');
      }
      const previews = capability.previewProfiles.slice();
      previews.sort((a, b) => a.size.width * a.size.height - b.size.width * b.size.height);
      const previewProfile = previews.find((item) => Math.abs(item.size.width / item.size.height -
        profile.size.width / profile.size.height) < 0.05) || previews[0];
      this.input = manager.createCameraInput(device);
      await this.input.open();
      this.check(token);
      this.receiver = image.createImageReceiver(profile.size, image.ImageFormat.JPEG, 2);
      const receiver = this.receiver;
      const photoSurface = await receiver.getReceivingSurfaceId();
      this.check(token);
      this.preview = manager.createPreviewOutput(previewProfile, surfaceId);
      this.photo = manager.createPhotoOutput(profile, photoSurface);
      this.session = manager.createSession<camera.PhotoSession>(camera.SceneMode.NORMAL_PHOTO);
      this.session.beginConfig();
      this.session.addInput(this.input);
      this.session.addOutput(this.preview);
      this.session.addOutput(this.photo);
      await this.session.commitConfig();
      this.check(token);
      if (this.session.hasFlash() && this.session.isFlashModeSupported(camera.FlashMode.FLASH_MODE_CLOSE)) {
        this.session.setFlashMode(camera.FlashMode.FLASH_MODE_CLOSE);
      }
      receiver.on('imageArrival', () => {
        if (token !== this.generation || this.receiving || !this.capturing) {
          return;
        }
        this.receiving = this.readFrame(receiver, token, onFrame, onError)
          .finally(() => {
            this.receiving = null;
          });
      });
      await this.session.start();
      this.check(token);
      const capture = (): void => {
        if (token !== this.generation || this.capturing || !this.photo) {
          return;
        }
        this.capturing = true;
        this.sampledAt = Date.now();
        this.timeout = setTimeout(() => {
          if (token === this.generation && this.capturing) {
            onError('采样超时，监测已停止，请检查摄像头后重试');
            this.release();
          }
        }, 15000);
        this.photo.capture({
          quality: camera.QualityLevel.QUALITY_LEVEL_LOW
        })
          .catch(() => {
            if (token === this.generation) {
              onError('拍照失败，监测已停止');
              this.release();
            }
          });
      };
      this.timer = setInterval(capture, intervalMs);
      capture();
    } catch (error) {
      if (token === this.generation) {
        await this.release();
        throw new Error((error as Error).message || '摄像头启动失败');
      }
      throw new Error('摄像头启动已取消');
    }
  }

  private check(token: number): void {
    if (token !== this.generation) {
      throw new Error('摄像头已停止');
    }
  }

  private async readFrame(receiver: image.ImageReceiver, token: number,
    onFrame: (frame: CameraFrame) => void, onError: (message: string) => void): Promise<void> {
    let captured: image.Image | null = null;
    let source: image.ImageSource | null = null;
    let pixelMap: image.PixelMap | null = null;
    const sampledAt = this.sampledAt;
    try {
      captured = await receiver.readLatestImage();
      const component = await captured.getComponent(image.ComponentType.JPEG);
      const jpeg = component.byteBuffer.slice(0);
      source = image.createImageSource(jpeg);
      pixelMap = await source.createPixelMap({
        desiredSize: {
          width: 320,
          height: 240
        },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      });
      const info = await pixelMap.getImageInfo();
      const buffer = new ArrayBuffer(info.size.width * info.size.height * 4);
      await pixelMap.readPixelsToBuffer(buffer);
      this.check(token);
      onFrame({
        sampledAt: sampledAt,
        jpeg: jpeg,
        pixels: new Uint8Array(buffer),
        width: info.size.width,
        height: info.size.height,
        preview: pixelMap
      });
      pixelMap = null;
    } catch (error) {
      if (token === this.generation) {
        onError('图像采样失败，监测已停止，请重新开启');
        // Do not await release here: release waits for this frame to finish.
        this.release();
      }
    } finally {
      if (pixelMap) {
        await pixelMap.release()
          .catch(() => { });
      }
      if (source) {
        await source.release()
          .catch(() => { });
      }
      if (captured) {
        await captured.release()
          .catch(() => { });
      }
      if (token === this.generation) {
        this.capturing = false;
        clearTimeout(this.timeout);
        this.timeout = -1;
      }
    }
  }

  async release(): Promise<void> {
    this.generation++;
    clearInterval(this.timer);
    clearTimeout(this.timeout);
    this.timer = -1;
    this.timeout = -1;
    if (this.closing) {
      return this.closing;
    }
    this.closing = this.close();
    try {
      await this.closing;
    } finally {
      this.closing = null;
    }
  }

  private async cleanup(action: () => Promise<void> | void): Promise<void> {
    try {
      await action();
    } catch (error) {
      // A failed native release must not skip the remaining camera resources.
    }
  }

  private async close(): Promise<void> {
    if (this.receiving) {
      await this.receiving.catch(() => { });
    }
    const session = this.session;
    const preview = this.preview;
    const photo = this.photo;
    const input = this.input;
    const receiver = this.receiver;
    this.session = null;
    this.preview = null;
    this.photo = null;
    this.input = null;
    this.receiver = null;
    if (session) {
      await this.cleanup(() => session.stop());
      await this.cleanup(() => session.release());
    }
    if (preview) {
      await this.cleanup(() => preview.release());
    }
    if (photo) {
      await this.cleanup(() => photo.release());
    }
    if (input) {
      await this.cleanup(() => input.close());
    }
    if (receiver) {
      await this.cleanup(() => receiver.off('imageArrival'));
      await this.cleanup(() => receiver.release());
    }
    this.capturing = false;
  }
}

export async function saveCameraPhoto(context: common.UIAbilityContext, name: string, data: ArrayBuffer): Promise<string> {
  const directory = `${context.filesDir}/camera_events`;
  if (!(await fileIo.access(directory))) {
    await fileIo.mkdir(directory);
  }
  const photoPath = `${directory}/${name}.jpg`;
  const file: fileIo.File = await fileIo.open(photoPath,
    fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
  try {
    let offset = 0;
    while (offset < data.byteLength) {
      const written = await fileIo.write(file.fd, data.slice(offset));
      if (!written) {
        throw new Error('图片保存失败');
      }
      offset += written;
    }
  } finally {
    await fileIo.close(file);
  }
  return photoPath;
}

export function removeCameraPhotos(context: common.UIAbilityContext, paths: string[]): number {
  const directory = `${context.filesDir}/camera_events/`;
  let failed = 0;
  paths.forEach((path) => {
    if (!path.startsWith(directory) || !/^[A-Za-z0-9_-]+\.jpg$/.test(path.slice(directory.length))) {
      failed++;
      return;
    }
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
      if (fileIo.accessSync(path)) {
        failed++;
      }
    } catch (error) {
      failed++;
    }
  });
  return failed;
}

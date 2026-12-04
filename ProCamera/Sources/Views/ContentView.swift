import SwiftUI
import AVFoundation
import Photos

struct ContentView: View {
    @State private var cameraAuthorized: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var photoAuthorized: PHAuthorizationStatus  = .notDetermined

    var body: some View {
        Group {
            switch cameraAuthorized {
            case .authorized:
                CameraView()
            case .notDetermined:
                PermissionRequestView {
                    AVCaptureDevice.requestAccess(for: .video) { granted in
                        DispatchQueue.main.async {
                            cameraAuthorized = granted ? .authorized : .denied
                        }
                    }
                }
            default:
                PermissionDeniedView()
            }
        }
        .onAppear { requestPhotoPermission() }
    }

    private func requestPhotoPermission() {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async { photoAuthorized = status }
        }
    }
}

struct PermissionRequestView: View {
    let onRequest: () -> Void
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "camera.fill").font(.system(size: 60)).foregroundColor(.blue)
            Text("需要相机权限").font(.title2.bold())
            Text("ProCamera 需要访问您的相机才能工作").foregroundColor(.secondary)
            Button("授权相机权限", action: onRequest)
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

struct PermissionDeniedView: View {
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "camera.slash").font(.system(size: 60)).foregroundColor(.red)
            Text("相机权限被拒绝").font(.title2.bold())
            Text("请前往 设置 → ProCamera → 相机 开启权限")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            Button("打开系统设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

import Foundation
import CoreMotion
import Combine

/// Publishes the device's roll angle (degrees) at ~30Hz using CMMotionManager,
/// driving the minimalist level-horizon line in the viewfinder.
/// Roll is derived from the device-motion gravity vector (accelerometer +
/// gyroscope fused), which stays stable without needing magnetometer
/// calibration. 0° means the phone is level (top edge upright); the sign
/// matches a clockwise tilt as positive.
@MainActor
final class LevelSensor: ObservableObject {
    @Published private(set) var rollDegrees: Double?

    private let motionManager = CMMotionManager()

    func start() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
            guard let self, self.motionManager.isDeviceMotionActive, let motion else { return }
            let gravity = motion.gravity
            // Keep the last usable angle when gravity has almost no projection onto the screen.
            guard hypot(gravity.x, gravity.y) >= 0.12 else { return }
            self.rollDegrees = atan2(gravity.x, -gravity.y) * 180.0 / .pi
        }
    }

    func stop() {
        motionManager.stopDeviceMotionUpdates()
        rollDegrees = nil
    }

    deinit {
        motionManager.stopDeviceMotionUpdates()
    }
}

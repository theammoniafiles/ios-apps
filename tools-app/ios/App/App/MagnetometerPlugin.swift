import Foundation
import UIKit
import Capacitor
import CoreMotion

@objc(MagnetometerPlugin)
public class MagnetometerPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "MagnetometerPlugin"
    public let jsName = "Magnetometer"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise)
    ]

    private let motionManager = CMMotionManager()
    private let queue = OperationQueue()

    @objc func start(_ call: CAPPluginCall) {
        guard motionManager.isMagnetometerAvailable else {
            call.reject("No magnetic field sensor on this device")
            return
        }
        motionManager.stopMagnetometerUpdates()
        motionManager.magnetometerUpdateInterval = 0.05
        motionManager.startMagnetometerUpdates(to: queue) { [weak self] data, error in
            guard let self = self, let field = data?.magneticField else { return }
            // CoreMotion reports microtesla, same unit as Android TYPE_MAGNETIC_FIELD.
            self.notifyListeners("reading", data: ["x": field.x, "y": field.y, "z": field.z])
        }
        call.resolve(["started": true])
    }

    @objc func stop(_ call: CAPPluginCall) {
        motionManager.stopMagnetometerUpdates()
        call.resolve()
    }
}

// Local plugins are not in capacitor.config packageClassList, so auto
// registration never loads this one. Register the instance explicitly.
class MainViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(MagnetometerPlugin())
        // Capacitor's delegation handler disables the pinch recognizer in
        // scrollViewWillBeginZooming and implements no other scroll
        // delegate methods, so dropping it only restores pinch zoom.
        if let scrollView = webView?.scrollView {
            scrollView.delegate = nil
            scrollView.pinchGestureRecognizer?.isEnabled = true
            scrollView.bouncesZoom = true
        }
    }
}

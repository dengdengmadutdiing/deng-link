import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var screenshotObserver: NSObjectProtocol?
  private var isChatScreenActive = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    screenshotObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.userDidTakeScreenshotNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.showChatScreenshotNotice()
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  deinit {
    if let screenshotObserver {
      NotificationCenter.default.removeObserver(screenshotObserver)
    }
  }

  private func showChatScreenshotNotice() {
    guard isChatScreenActive else { return }
    guard let windowScene = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive }),
      let window = windowScene.windows.first(where: { $0.isKeyWindow }),
      var presenter = window.rootViewController
    else {
      return
    }
    while let presented = presenter.presentedViewController {
      presenter = presented
    }
    guard !(presenter is UIAlertController) else { return }
    let alert = UIAlertController(
      title: "Privacy Notice",
      message: "Users on Deng Link are protected according to Deng Link policy on privacy and security.",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "OK", style: .default))
    presenter.present(alert, animated: true)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let privacyChannel = FlutterMethodChannel(
      name: "deng_link/chat_privacy",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    privacyChannel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "enable":
        self?.isChatScreenActive = true
        result(nil)
      case "disable":
        self?.isChatScreenActive = false
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

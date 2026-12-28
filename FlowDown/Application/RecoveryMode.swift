import Foundation
import UIKit

enum RecoveryMode {
    static var isActivated: Bool { error != nil }
    private(set) static var error: Error?

    static func assertSandboxed() {
        #if targetEnvironment(macCatalyst)
            let probe = "/tmp/sandbox.test.\(UUID().uuidString)"
            FileManager.default.createFile(atPath: probe, contents: nil, attributes: nil)
            if FileManager.default.fileExists(atPath: probe) {
                fatalError("this app should not run outside of sandbox which may cause trouble.")
            }
        #endif
    }

    static func launch(with error: Error) -> Never {
        self.error = error
        UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, nil)
        fatalError()
    }

    static func resetApplication() -> Never {
        debugPrint("\(#file) \(#function) \(self)")
        assertSandboxed()
        UserDefaults.resetStandardUserDefaults()
        UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)
        UserDefaults.standard.synchronize()
        for dir in ([.documentDirectory, .libraryDirectory, .cachesDirectory, .trashDirectory] as [FileManager.SearchPathDirectory])
            .flatMap({ FileManager.default.urls(for: $0, in: .userDomainMask) })
        {
            try? FileManager.default.removeItem(at: dir)
        }
        terminateApplication()
    }
}

class RecoveryModeViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let powerButton = UIImageView(image: UIImage(systemName: "power.circle.fill")).with {
            $0.tintColor = .gray.withAlphaComponent(0.025)
            $0.contentMode = .scaleAspectFit
        }
        view.addSubview(powerButton)
        powerButton.snp.makeConstraints { make in
            make.width.height.lessThanOrEqualTo(500)
            make.width.height.lessThanOrEqualToSuperview().inset(50)
            make.center.equalToSuperview()
        }

        let recoverText = """
        There seems to be a problem with the application. You can reset or restart it.
        Il semble y avoir un problème avec l'application. Vous pouvez la réinitialiser ou la redémarrer.
        Es scheint ein Problem mit der Anwendung zu geben. Sie können sie zurücksetzen oder neu starten.
        Parece que hay un problema con la aplicación. Puedes restablecerla o reiniciarla.
        アプリケーションに問題が発生したようです。リセットまたは再起動を選択できます。
        应用程序似乎出了问题。您可以选择重置或重新启动。

        \(RecoveryMode.error?.localizedDescription ?? "")
        """.trimmingCharacters(in: .whitespacesAndNewlines)

        let style = NSMutableParagraphStyle().with {
            $0.alignment = .center
            $0.lineSpacing = 2
            $0.paragraphSpacing = 8
        }
        let label = UILabel().with {
            $0.numberOfLines = 0
            $0.backgroundColor = .clear
            $0.attributedText = NSAttributedString(string: recoverText, attributes: [.paragraphStyle: style, .font: UIFont.preferredFont(forTextStyle: .footnote)])
        }
        view.addSubview(label)
        label.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.width.lessThanOrEqualTo(350)
            make.width.height.lessThanOrEqualToSuperview().inset(50)
        }

        for (symbol, tint, action, alignRight) in [
            ("trash.fill", UIColor.systemRed, #selector(resetApplication), false),
            ("stop.fill", UIColor.systemBlue, #selector(terminate), true),
        ] {
            let button = UIButton().with {
                $0.setImage(UIImage(systemName: symbol), for: .normal)
                $0.tintColor = tint
                $0.addTarget(self, action: action, for: .touchUpInside)
            }
            view.addSubview(button)
            button.snp.makeConstraints { make in
                if alignRight { make.right.equalTo(label.snp.right) } else { make.left.equalTo(label.snp.left) }
                make.top.equalTo(label.snp.bottom).offset(50)
                make.width.height.equalTo(50)
            }
        }
    }

    @objc func resetApplication() { RecoveryMode.resetApplication() }
    @objc func terminate() { terminateApplication() }
}

import SwiftUI
import SafariServices

/// SwiftUI wrapper around `SFSafariViewController`, used to present the OAuth
/// authorization page. Plain Safari is required (vs. `ASWebAuthenticationSession`)
/// because the redirect URI is `http://localhost:1455/...` - `ASWebAuth` can't
/// dismiss on an `http` callback scheme.
public struct SafariView: UIViewControllerRepresentable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        let vc = SFSafariViewController(url: url, configuration: config)
        vc.dismissButtonStyle = .close
        return vc
    }

    public func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

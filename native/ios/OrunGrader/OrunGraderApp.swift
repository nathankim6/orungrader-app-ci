import SwiftUI
import UIKit
import Combine

// Kept for legacy source files still compiled by the project; no notebook is initialized.
// Explicit alias preserves the property-wrapper API with the Xcode 27 SDK.
typealias ValueState<Value> = SwiftUI.State<Value>

/// Brand palette shared by the native shell (launch screen, splash, offline state).
enum Brand {
    static let navy = UIColor(red: 247 / 255, green: 245 / 255, blue: 246 / 255, alpha: 1)    // launch/splash #F7F5F6
    static let ink = UIColor(red: 53 / 255, green: 52 / 255, blue: 70 / 255, alpha: 1)        // web --label #353446
    static let paper = UIColor(red: 247 / 255, green: 245 / 255, blue: 246 / 255, alpha: 1)   // web --bg #F7F5F6
    static let action = UIColor(red: 130 / 255, green: 108 / 255, blue: 171 / 255, alpha: 1)  // web --accent #826CAB
    static let beam = UIColor(red: 130 / 255, green: 108 / 255, blue: 171 / 255, alpha: 1)    // load line, accent
}

// Scene-based UIKit host: a real UIWindow owns the status bar so the shell can match
// light/dark status icons to whatever colour the web page paints under it.
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = Brand.navy
        window.tintColor = Brand.action
        window.rootViewController = ShellViewController()
        window.makeKeyAndVisible()
        self.window = window
    }
}

final class ShellViewController: UIHostingController<ShellRoot> {
    private let session: WebSession
    private var observers = Set<AnyCancellable>()
    init() {
        let session = WebSession()
        self.session = session
        super.init(rootView: ShellRoot(session: session))
        session.$chromeIsDark.combineLatest(session.$showSplash)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                UIView.animate(withDuration: 0.25) { self?.setNeedsStatusBarAppearanceUpdate() }
            }
            .store(in: &observers)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() { super.viewDidLoad(); view.backgroundColor = Brand.navy }
    override var preferredStatusBarStyle: UIStatusBarStyle {
        (!session.showSplash && session.chromeIsDark) ? .lightContent : .darkContent
    }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
}

struct ShellRoot: View {
    @ObservedObject var session: WebSession
    var body: some View {
        ZStack {
            // Paints the status-bar strip (and landscape side insets) in the page's own top colour.
            Color(uiColor: session.chromeColor).ignoresSafeArea()
            WebStudyView(session: session)
            if session.showSplash {
                SplashView().transition(.opacity).zIndex(2)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: session.chromeColor)
        .animation(.easeOut(duration: 0.45), value: session.showSplash)
    }
}

/// Continues the system launch screen (same navy and centred mark), then adds the wordmark.
struct SplashView: View {
    @ValueState private var revealed = false
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color(uiColor: Brand.navy)
                Image("LaunchLogo")
                    .resizable().scaledToFit()
                    .frame(width: 200, height: 200)
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    .scaleEffect(revealed ? 0.96 : 1)
                VStack(spacing: 6) {
                    Text("ORUN CHECKER")
                        .font(.system(size: 28, weight: .black))
                        .tracking(1.2)
                        .foregroundStyle(Color(uiColor: Brand.action))
                    Text("옳은 AI채점")
                        .font(.system(size: 15, weight: .medium))
                        .opacity(0.78)
                }
                .foregroundStyle(Color(uiColor: Brand.ink))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2 + 142)
                .opacity(revealed ? 1 : 0)
                .offset(y: revealed ? 0 : 8)
                ProgressView()
                    .tint(Color(uiColor: Brand.action))
                    .position(x: proxy.size.width / 2, y: proxy.size.height - max(proxy.safeAreaInsets.bottom, 16) - 44)
                    .opacity(revealed ? 1 : 0)
            }
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("옳은 AI채점 시작 중")
        .onAppear { withAnimation(.easeOut(duration: 0.5).delay(0.12)) { revealed = true } }
    }
}

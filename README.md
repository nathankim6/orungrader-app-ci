# 옳은 AI채점 (ORUN CHECKER) app shells

Native iOS (SwiftUI + WKWebView) and Android (WebView) shells for https://orun-grader.netlify.app/.

- Bundle / package: `com.orungrader.app`
- Google sign-in runs in the system sheet (ASWebAuthenticationSession / Custom Tab) and returns to `com.orungrader.app://auth-callback`.
- Camera / photo inputs, file export (PDF, Excel, CSV, photos), preview and print are bridged natively.
- `ios-archive.yml` builds an unsigned archive only; signing and store upload happen outside CI.

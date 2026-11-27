package com.orungrader.app;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.ContentValues;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.ColorStateList;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.print.PrintAttributes;
import android.print.PrintManager;
import android.provider.MediaStore;
import android.util.Base64;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.webkit.CookieManager;
import android.webkit.MimeTypeMap;
import android.webkit.PermissionRequest;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;
import android.widget.Toast;
import androidx.core.content.FileProvider;
import androidx.webkit.WebMessageCompat;
import androidx.webkit.WebViewCompat;
import androidx.webkit.WebViewFeature;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/** Full-screen 옳은 AI채점 WebView with native sign-in, camera/photo upload, file export and print. */
public class MainActivity extends Activity {
    private static final int REQ_FILE_CHOOSER = 1;
    private static final int MAX_FILE_BYTES = 25 * 1024 * 1024;

    // Brand palette (web --bg #F7F5F6, --label #353446, --accent #826CAB).
    private static final int PAPER = 0xFFF7F5F6;
    private static final int INK = 0xFF353446;
    private static final int ACCENT = 0xFF826CAB;

    private WebView web;
    private ProgressBar progress;
    private View webError;
    private View topBar;
    private View bottomBar;
    private FrameLayout splash;
    private boolean splashHidden;
    private boolean topDark;
    private boolean bottomDark;
    private boolean authInFlight;
    private String shellScript;
    private SharedPreferences authPrefs;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private android.net.ConnectivityManager.NetworkCallback networkCallback;
    private ValueCallback<Uri[]> fileCallback;
    private Uri cameraOutput;
    private int dp;

    // In-progress file transfer from the page (bytes only).
    private ByteArrayOutputStream transfer;
    private String transferName;
    private String transferMime;
    private int transferSize;
    private boolean transferPreview;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        dp = Math.round(getResources().getDisplayMetrics().density);
        authPrefs = getSharedPreferences("native-auth", MODE_PRIVATE);
        configureWindow();
        FrameLayout shell = new FrameLayout(this);
        shell.setBackgroundColor(PAPER);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        topBar = new View(this);
        topBar.setBackgroundColor(PAPER);
        bottomBar = new View(this);
        bottomBar.setBackgroundColor(PAPER);
        root.addView(topBar, new LinearLayout.LayoutParams(-1, 0));
        // Edge-to-edge: the strips under the status and navigation bars take the page's own
        // edge colours, so the web content reads as the app's own screen.
        root.setOnApplyWindowInsetsListener((v, insets) -> {
            int top, bottom, left, right;
            if (Build.VERSION.SDK_INT >= 30) {
                android.graphics.Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                android.graphics.Insets ime = insets.getInsets(WindowInsets.Type.ime());
                top = bars.top; bottom = Math.max(bars.bottom, ime.bottom); left = bars.left; right = bars.right;
            } else {
                top = insets.getSystemWindowInsetTop(); bottom = insets.getSystemWindowInsetBottom();
                left = insets.getSystemWindowInsetLeft(); right = insets.getSystemWindowInsetRight();
            }
            setHeight(topBar, top);
            setHeight(bottomBar, bottom);
            v.setPadding(left, 0, right, 0);
            return insets;
        });

        FrameLayout content = new FrameLayout(this);
        root.addView(content, new LinearLayout.LayoutParams(-1, 0, 1f));
        root.addView(bottomBar, new LinearLayout.LayoutParams(-1, 0));
        shell.addView(root, new FrameLayout.LayoutParams(-1, -1));
        content.addView(buildWebPane(), new FrameLayout.LayoutParams(-1, -1));

        splash = buildSplash();
        shell.addView(splash, new FrameLayout.LayoutParams(-1, -1));
        setContentView(shell);
        setBarIcons(false, false);
        if (state != null) { web.restoreState(state); hideSplash(false); } else web.loadUrl(UrlPolicy.HOME);
        handleAuthIntent(getIntent());
        mainHandler.postDelayed(() -> hideSplash(true), 12000);
        watchNetwork();
    }

    /** When the connection comes back while the offline screen is up, reopen automatically. */
    private void watchNetwork() {
        android.net.ConnectivityManager cm = getSystemService(android.net.ConnectivityManager.class);
        if (cm == null) return;
        networkCallback = new android.net.ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(android.net.Network network) {
                mainHandler.postDelayed(() -> {
                    if (webError == null || webError.getVisibility() != View.VISIBLE || isFinishing()) return;
                    webError.setVisibility(View.GONE);
                    String current = web.getUrl();
                    web.loadUrl(UrlPolicy.isTrusted(current) ? current : UrlPolicy.HOME);
                }, 1500);
            }
        };
        try { cm.registerDefaultNetworkCallback(networkCallback); } catch (RuntimeException e) { networkCallback = null; }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        handleAuthIntent(intent);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (authInFlight) {
            // Returned from the sign-in tab without a callback: cancelled. Reset the login page.
            authInFlight = false;
            clearPendingAuth();
            String current = web.getUrl();
            if (UrlPolicy.isTrusted(current)) web.reload(); else web.loadUrl(UrlPolicy.HOME);
        }
    }

    // ---------------- Shell ----------------

    private void configureWindow() {
        Window w = getWindow();
        if (Build.VERSION.SDK_INT >= 30) {
            w.setDecorFitsSystemWindows(false);
        } else {
            w.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                    | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION);
        }
        w.setStatusBarColor(Color.TRANSPARENT);
        w.setNavigationBarColor(Color.TRANSPARENT);
        if (Build.VERSION.SDK_INT >= 29) {
            w.setStatusBarContrastEnforced(false);
            w.setNavigationBarContrastEnforced(false);
        }
        if (Build.VERSION.SDK_INT >= 28) {
            WindowManager.LayoutParams lp = w.getAttributes();
            lp.layoutInDisplayCutoutMode = Build.VERSION.SDK_INT >= 30
                    ? WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                    : WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
            w.setAttributes(lp);
        }
    }

    private static void setHeight(View v, int h) {
        ViewGroup.LayoutParams lp = v.getLayoutParams();
        if (lp != null && lp.height != h) { lp.height = h; v.setLayoutParams(lp); }
    }

    /** Dark backgrounds get light icons and vice versa. */
    @SuppressWarnings("deprecation")
    private void setBarIcons(boolean darkTop, boolean darkBottom) {
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController c = getWindow().getInsetsController();
            if (c == null) return;
            c.setSystemBarsAppearance(darkTop ? 0 : WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS,
                    WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS);
            c.setSystemBarsAppearance(darkBottom ? 0 : WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS,
                    WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS);
        } else {
            View decor = getWindow().getDecorView();
            int f = decor.getSystemUiVisibility();
            if (Build.VERSION.SDK_INT >= 23) f = darkTop ? f & ~View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR : f | View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
            if (Build.VERSION.SDK_INT >= 26) f = darkBottom ? f & ~View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR : f | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
            decor.setSystemUiVisibility(f);
        }
    }

    private static boolean isDark(int color) {
        return (0.299 * Color.red(color) + 0.587 * Color.green(color) + 0.114 * Color.blue(color)) / 255.0 < 0.6;
    }

    private void applyChrome(int top, int bottom) {
        topBar.setBackgroundColor(top);
        bottomBar.setBackgroundColor(bottom);
        topDark = isDark(top);
        bottomDark = isDark(bottom);
        if (splashHidden) setBarIcons(topDark, bottomDark);
    }

    /** Continues the system splash (same light background and mascot), then adds the wordmark. */
    private FrameLayout buildSplash() {
        FrameLayout s = new FrameLayout(this);
        s.setBackgroundColor(PAPER);
        s.setClickable(true);
        s.setContentDescription("옳은 AI채점 시작 중");
        ImageView logo = new ImageView(this);
        logo.setImageResource(R.drawable.launch_logo);
        logo.setScaleType(ImageView.ScaleType.FIT_CENTER);
        logo.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        s.addView(logo, new FrameLayout.LayoutParams(150 * dp, 150 * dp, Gravity.CENTER));
        LinearLayout words = new LinearLayout(this);
        words.setOrientation(LinearLayout.VERTICAL);
        words.setGravity(Gravity.CENTER_HORIZONTAL);
        TextView name = new TextView(this);
        name.setText("ORUN CHECKER");
        name.setTextColor(ACCENT);
        name.setTextSize(26);
        name.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        name.setLetterSpacing(0.04f);
        TextView sub = new TextView(this);
        sub.setText("옳은 AI채점");
        sub.setTextColor(INK);
        sub.setTextSize(15);
        sub.setPadding(0, 4 * dp, 0, 0);
        words.addView(name);
        words.addView(sub);
        s.addView(words, new FrameLayout.LayoutParams(-2, -2, Gravity.CENTER));
        words.setTranslationY(124 * dp);
        words.setAlpha(0f);
        words.animate().alpha(1f).translationY(116 * dp).setStartDelay(150).setDuration(450).start();
        ProgressBar spinner = new ProgressBar(this);
        spinner.setIndeterminateTintList(ColorStateList.valueOf(ACCENT));
        FrameLayout.LayoutParams sp = new FrameLayout.LayoutParams(26 * dp, 26 * dp, Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        sp.bottomMargin = 72 * dp;
        s.addView(spinner, sp);
        return s;
    }

    private void hideSplash(boolean animated) {
        if (splashHidden || splash == null) return;
        splashHidden = true;
        setBarIcons(topDark, bottomDark);
        if (!animated) { splash.setVisibility(View.GONE); return; }
        splash.animate().alpha(0f).setDuration(420).withEndAction(() -> splash.setVisibility(View.GONE)).start();
    }

    private void configureShellBridge(WebView view) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) return;
        try (InputStream input = getAssets().open("orun-grader-shell.js")) {
            ByteArrayOutputStream bytes = new ByteArrayOutputStream();
            byte[] chunk = new byte[4096];
            int read;
            while ((read = input.read(chunk)) != -1) bytes.write(chunk, 0, read);
            shellScript = new String(bytes.toByteArray(), StandardCharsets.UTF_8);
            Set<String> trustedOrigin = Collections.singleton("https://" + UrlPolicy.HOST);
            WebViewCompat.addWebMessageListener(view, "__orunGraderShell", trustedOrigin,
                    (source, message, origin, mainFrame, reply) -> {
                        if (!mainFrame || source != web || !UrlPolicy.isTrusted(origin.toString())
                                || message.getType() != WebMessageCompat.TYPE_STRING) return;
                        String payload = message.getData();
                        if (payload == null || payload.length() > 300000) return;
                        runOnUiThread(() -> handleShellMessage(payload));
                    });
            if (WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
                WebViewCompat.addDocumentStartJavaScript(view, shellScript, trustedOrigin);
            }
        } catch (IOException | UnsupportedOperationException error) {
            shellScript = null;
        }
    }

    private void handleShellMessage(String payload) {
        try {
            JSONObject o = new JSONObject(payload);
            String op = o.optString("op", "chrome");
            switch (op) {
                case "chrome":
                    applyChrome(rgb(o.getJSONArray("top")), rgb(o.getJSONArray("bottom")));
                    break;
                case "begin": {
                    int size = o.getInt("size");
                    if (size <= 0 || size > MAX_FILE_BYTES) throw new IOException("size");
                    transfer = new ByteArrayOutputStream(size);
                    transferName = FilePolicy.safeName(o.optString("name", "export"), o.optString("mime", ""));
                    transferMime = FilePolicy.mimeFor(transferName);
                    transferSize = size;
                    transferPreview = o.optBoolean("preview", false);
                    if (transferName == null) throw new IOException("type");
                    break;
                }
                case "chunk": {
                    if (transfer == null) throw new IOException("state");
                    byte[] bytes = Base64.decode(o.getString("data"), Base64.DEFAULT);
                    if (transfer.size() + bytes.length > transferSize) throw new IOException("size");
                    transfer.write(bytes);
                    break;
                }
                case "end":
                    if (transfer == null || transfer.size() != transferSize) throw new IOException("size");
                    finishTransfer();
                    break;
                case "print":
                    printPage(o.optString("title", "옳은 AI채점"));
                    break;
                case "error":
                    resetTransfer();
                    toast("파일을 준비하지 못했어요. 다시 시도해 주세요.");
                    break;
                default:
                    break;
            }
        } catch (Exception ignored) {
            if (payload.contains("\"op\":\"chunk\"") || payload.contains("\"op\":\"begin\"") || payload.contains("\"op\":\"end\"")) {
                resetTransfer();
                toast("파일을 준비하지 못했어요. PDF, Excel, CSV, 사진 파일(최대 25MB)만 지원해요.");
            }
        }
    }

    private void resetTransfer() {
        transfer = null; transferName = null; transferMime = null; transferSize = 0; transferPreview = false;
    }

    private void finishTransfer() throws IOException {
        byte[] data = transfer.toByteArray();
        String name = transferName, mime = transferMime;
        boolean preview = transferPreview;
        resetTransfer();
        if (!FilePolicy.validHeader(data, name)) throw new IOException("header");
        if (preview) {
            Uri uri = writeShared(data, name);
            Intent view = new Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            try { startActivity(view); }
            catch (ActivityNotFoundException e) { share(uri, mime); }
            return;
        }
        if (Build.VERSION.SDK_INT >= 29) {
            ContentValues values = new ContentValues();
            values.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
            values.put(MediaStore.MediaColumns.MIME_TYPE, mime);
            values.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS);
            Uri item = getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
            if (item != null) {
                try (OutputStream out = getContentResolver().openOutputStream(item)) {
                    if (out == null) throw new IOException("open");
                    out.write(data);
                }
                toast("다운로드 폴더에 저장했어요: " + name);
                return;
            }
        }
        share(writeShared(data, name), mime);
    }

    private Uri writeShared(byte[] data, String name) throws IOException {
        File dir = new File(getCacheDir(), "exports");
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("dir");
        File[] old = dir.listFiles();
        if (old != null) for (File f : old) //noinspection ResultOfMethodCallIgnored
            f.delete();
        File file = new File(dir, name);
        try (FileOutputStream out = new FileOutputStream(file)) { out.write(data); }
        return FileProvider.getUriForFile(this, getPackageName() + ".files", file);
    }

    private void share(Uri uri, String mime) {
        Intent send = new Intent(Intent.ACTION_SEND).setType(mime).putExtra(Intent.EXTRA_STREAM, uri)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try { startActivity(Intent.createChooser(send, "파일 보내기")); }
        catch (ActivityNotFoundException e) { toast("파일을 열 수 있는 앱이 없어요."); }
    }

    private void printPage(String title) {
        PrintManager pm = getSystemService(PrintManager.class);
        if (pm == null) return;
        String job = (title == null || title.trim().isEmpty()) ? "옳은 AI채점" : title.trim();
        pm.print(job, web.createPrintDocumentAdapter(job), new PrintAttributes.Builder()
                .setMediaSize(PrintAttributes.MediaSize.ISO_A4).build());
    }

    private static int rgb(org.json.JSONArray a) throws org.json.JSONException {
        if (a.length() != 3) throw new org.json.JSONException("rgb");
        int r = a.getInt(0), g = a.getInt(1), b = a.getInt(2);
        if (r < 0 || r > 255 || g < 0 || g > 255 || b < 0 || b > 255) throw new org.json.JSONException("range");
        return Color.rgb(r, g, b);
    }

    // ---------------- Google sign-in ----------------

    private void beginNativeSignIn(String url) {
        String[] request = NativeAuth.rewrite(url);
        if (request == null) return;
        authPrefs.edit().putString("return", request[1]).putLong("at", System.currentTimeMillis()).apply();
        Intent tab = new Intent(Intent.ACTION_VIEW, Uri.parse(request[0]));
        Bundle extras = new Bundle();
        extras.putBinder("android.support.customtabs.extra.SESSION", null);   // Custom Tab, no service binding
        tab.putExtras(extras);
        tab.putExtra("android.support.customtabs.extra.TOOLBAR_COLOR", PAPER);
        tab.putExtra("android.support.customtabs.extra.TITLE_VISIBILITY", 1);
        tab.putExtra("androidx.browser.customtabs.extra.SHARE_STATE", 2);
        tab.addCategory(Intent.CATEGORY_BROWSABLE);
        try {
            startActivity(tab);
            authInFlight = true;
        } catch (ActivityNotFoundException e) {
            clearPendingAuth();
            toast("Google 로그인을 열 수 있는 브라우저가 없어요.");
            web.reload();
        }
    }

    private void clearPendingAuth() {
        authPrefs.edit().remove("return").remove("at").apply();
    }

    private void handleAuthIntent(Intent intent) {
        if (intent == null || !Intent.ACTION_VIEW.equals(intent.getAction()) || intent.getData() == null) return;
        String callback = intent.getDataString();
        setIntent(new Intent(this, MainActivity.class));   // consume once
        if (!NativeAuth.isCallback(callback)) return;
        authInFlight = false;
        String returnUrl = authPrefs.getString("return", null);
        long at = authPrefs.getLong("at", 0);
        long age = System.currentTimeMillis() - at;
        clearPendingAuth();
        // Only a callback for a sign-in this app started (and recently) is accepted.
        if (returnUrl == null || at <= 0 || age < 0 || age > NativeAuth.MAX_PENDING_MS) return;
        String target = NativeAuth.completion(returnUrl, callback);
        webError.setVisibility(View.GONE);
        hideSplash(false);
        if (target != null) web.loadUrl(target); else web.loadUrl(returnUrl);
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        web.saveState(out);
    }

    // ---------------- Web ----------------

    private View buildWebPane() {
        FrameLayout frame = new FrameLayout(this);
        web = new WebView(this);
        configureWebView(web);
        frame.addView(web, new FrameLayout.LayoutParams(-1, -1));
        progress = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        progress.setMax(100);
        progress.setProgressTintList(ColorStateList.valueOf(ACCENT));
        progress.setProgressBackgroundTintList(ColorStateList.valueOf(Color.TRANSPARENT));
        progress.setVisibility(View.GONE);
        frame.addView(progress, new FrameLayout.LayoutParams(-1, 3 * dp, Gravity.TOP));

        LinearLayout err = new LinearLayout(this);
        err.setOrientation(LinearLayout.VERTICAL);
        err.setGravity(Gravity.CENTER);
        err.setBackgroundColor(PAPER);
        err.setPadding(32 * dp, 24 * dp, 32 * dp, 24 * dp);
        err.setClickable(true);
        ImageView mark = new ImageView(this);
        mark.setImageResource(R.drawable.launch_logo);
        mark.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout.LayoutParams bp = new LinearLayout.LayoutParams(112 * dp, 112 * dp);
        bp.bottomMargin = 20 * dp;
        err.addView(mark, bp);
        TextView title = new TextView(this);
        title.setText("연결할 수 없어요");
        title.setTextColor(INK);
        title.setTextSize(22);
        title.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        title.setGravity(Gravity.CENTER);
        err.addView(title);
        TextView msg = new TextView(this);
        msg.setText("인터넷 연결을 확인한 뒤 다시 시도해 주세요.");
        msg.setGravity(Gravity.CENTER);
        msg.setTextColor(0x9E353446);
        msg.setTextSize(15);
        msg.setPadding(0, 10 * dp, 0, 0);
        err.addView(msg);
        TextView retry = new TextView(this);
        retry.setText("다시 시도");
        retry.setTextColor(Color.WHITE);
        retry.setTextSize(16);
        retry.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        retry.setGravity(Gravity.CENTER);
        retry.setMinWidth(180 * dp);
        retry.setPadding(28 * dp, 0, 28 * dp, 0);
        GradientDrawable pill = new GradientDrawable();
        pill.setColor(ACCENT);
        pill.setCornerRadius(26 * dp);
        retry.setBackground(pill);
        retry.setElevation(4 * dp);
        retry.setClickable(true);
        retry.setFocusable(true);
        retry.setContentDescription("채점 화면 다시 열기");
        retry.setOnClickListener(v -> {
            webError.setVisibility(View.GONE);
            String current = web.getUrl();
            web.loadUrl(UrlPolicy.isTrusted(current) ? current : UrlPolicy.HOME);
        });
        LinearLayout.LayoutParams rp = new LinearLayout.LayoutParams(-2, 52 * dp);
        rp.topMargin = 30 * dp;
        err.addView(retry, rp);
        err.setVisibility(View.GONE);
        webError = err;
        frame.addView(err, new FrameLayout.LayoutParams(-1, -1));
        return frame;
    }

    private void configureWebView(WebView w) {
        WebSettings s = w.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setAllowFileAccess(false);
        s.setAllowContentAccess(false);
        s.setAllowFileAccessFromFileURLs(false);
        s.setAllowUniversalAccessFromFileURLs(false);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        s.setSafeBrowsingEnabled(true);
        s.setGeolocationEnabled(false);
        s.setSupportMultipleWindows(false);
        s.setJavaScriptCanOpenWindowsAutomatically(false);
        s.setSaveFormData(false);
        s.setSupportZoom(false);
        s.setBuiltInZoomControls(false);
        s.setDisplayZoomControls(false);
        s.setUserAgentString(s.getUserAgentString() + " OrunGraderApp/" + BuildConfig.VERSION_NAME);
        w.setBackgroundColor(PAPER);
        w.setOverScrollMode(View.OVER_SCROLL_NEVER);
        CookieManager cm = CookieManager.getInstance();
        cm.setAcceptCookie(true);
        cm.setAcceptThirdPartyCookies(w, false);
        configureShellBridge(w);

        w.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView v, WebResourceRequest r) {
                String url = r.getUrl().toString();
                if (NativeAuth.isAuthorize(url)) {
                    // Google refuses embedded WebViews: hand only this request to a Custom Tab.
                    if (r.isForMainFrame() && UrlPolicy.isTrusted(v.getUrl())) beginNativeSignIn(url);
                    return true;
                }
                if (UrlPolicy.isTrusted(url)) return false;
                openExternal(url);
                return true;
            }
            @Override public void onPageStarted(WebView v, String url, Bitmap icon) {
                progress.setVisibility(View.VISIBLE);
                progress.setProgress(8);
            }
            @Override public void onPageFinished(WebView v, String url) {
                progress.setVisibility(View.GONE);
                if (!splashHidden) mainHandler.postDelayed(() -> hideSplash(true), 350);
                if (shellScript != null && UrlPolicy.isTrusted(url)
                        && !WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
                    v.evaluateJavascript(shellScript, null);
                }
            }
            @Override public void onReceivedError(WebView v, WebResourceRequest r, WebResourceError e) {
                if (r.isForMainFrame()) showWebError();
            }
            @Override public void onReceivedSslError(WebView v, android.webkit.SslErrorHandler h, android.net.http.SslError e) {
                h.cancel();
                showWebError();
            }
        });
        w.setWebChromeClient(new WebChromeClient() {
            @Override public void onProgressChanged(WebView v, int p) { progress.setProgress(Math.max(8, p)); }
            @Override public void onPermissionRequest(PermissionRequest r) { r.deny(); }
            @Override public boolean onShowFileChooser(WebView v, ValueCallback<Uri[]> cb, FileChooserParams params) {
                if (fileCallback != null) fileCallback.onReceiveValue(null);
                fileCallback = cb;
                cameraOutput = null;
                try {
                    startActivityForResult(chooserIntent(params), REQ_FILE_CHOOSER);
                } catch (ActivityNotFoundException | IOException | IllegalArgumentException e) {
                    fileCallback = null;
                    cameraOutput = null;
                    return false;
                }
                return true;
            }
        });
        w.setDownloadListener((url, ua, cd, mime, len) -> {
            if (url != null && url.startsWith("https://")) openExternal(url);
        });
    }

    /** Photo inputs offer the camera; capture="environment" opens it directly. */
    private Intent chooserIntent(WebChromeClient.FileChooserParams params) throws IOException {
        Intent pick = params.createIntent();
        if (params.getMode() == WebChromeClient.FileChooserParams.MODE_OPEN_MULTIPLE) pick.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
        boolean images = false;
        for (String t : params.getAcceptTypes()) if (t != null && t.toLowerCase(Locale.ROOT).startsWith("image/")) images = true;
        if (!images) return pick;
        Intent camera = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
        File dir = new File(getCacheDir(), "captures");
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("dir");
        File photo = File.createTempFile("capture-", ".jpg", dir);
        cameraOutput = FileProvider.getUriForFile(this, getPackageName() + ".files", photo);
        camera.putExtra(MediaStore.EXTRA_OUTPUT, cameraOutput);
        camera.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);
        if (params.isCaptureEnabled() && camera.resolveActivity(getPackageManager()) != null) return camera;
        Intent chooser = Intent.createChooser(pick, "사진 선택");
        if (camera.resolveActivity(getPackageManager()) != null) chooser.putExtra(Intent.EXTRA_INITIAL_INTENTS, new Intent[] { camera });
        return chooser;
    }

    @Override
    protected void onActivityResult(int req, int result, Intent data) {
        super.onActivityResult(req, result, data);
        if (req != REQ_FILE_CHOOSER || fileCallback == null) return;
        Uri[] picked = null;
        if (result == RESULT_OK) {
            if (data != null && (data.getData() != null || data.getClipData() != null)) {
                List<Uri> uris = new ArrayList<>();
                if (data.getClipData() != null) {
                    for (int i = 0; i < data.getClipData().getItemCount(); i++) uris.add(data.getClipData().getItemAt(i).getUri());
                } else uris.add(data.getData());
                picked = uris.toArray(new Uri[0]);
            } else if (cameraOutput != null) {
                picked = new Uri[] { cameraOutput };
            }
        }
        fileCallback.onReceiveValue(picked);
        fileCallback = null;
        cameraOutput = null;
    }

    private void showWebError() {
        webError.setVisibility(View.VISIBLE);
        progress.setVisibility(View.GONE);
        applyChrome(PAPER, PAPER);
        hideSplash(true);
    }

    private void openExternal(String url) {
        if (!UrlPolicy.isExternalAllowed(url)) return;
        try {
            startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE));
        } catch (ActivityNotFoundException e) {
            Toast.makeText(this, "열 수 있는 앱이 없어요.", Toast.LENGTH_SHORT).show();
        }
    }

    private void toast(String text) {
        Toast.makeText(this, text, Toast.LENGTH_LONG).show();
    }

    @Override
    public void onBackPressed() {
        if (web.canGoBack()) { web.goBack(); return; }
        super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        mainHandler.removeCallbacksAndMessages(null);
        if (networkCallback != null) {
            try { getSystemService(android.net.ConnectivityManager.class).unregisterNetworkCallback(networkCallback); } catch (RuntimeException ignored) { }
            networkCallback = null;
        }
        if (fileCallback != null) { fileCallback.onReceiveValue(null); fileCallback = null; }
        if (web != null) { ((ViewGroup) web.getParent()).removeView(web); web.destroy(); }
        super.onDestroy();
    }
}

package dev.picorv.docs;

import android.app.Activity;
import android.os.Bundle;
import android.webkit.WebSettings;
import android.webkit.WebView;

/**
 * The documentation site (build/site-offline, copied into assets/picorv-docs by
 * tools/docs/android/build_apk.py) shown in a WebView. Pages are loaded from the
 * APK's own assets, so nothing needs a connection; links that leave the site open in
 * the browser. The back button walks the page history, and the page state survives a
 * rotation.
 */
public class MainActivity extends Activity {
    private static final String START = "file:///android_asset/picorv-docs/index.html";
    private static final String SITE = "file:///android_asset/picorv-docs/";

    private WebView web;

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        web = new WebView(this);
        setContentView(web);

        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);          // the theme, search and navigation are scripts
        s.setDomStorageEnabled(true);          // the light/dark choice is kept in localStorage
        s.setAllowFileAccess(true);            // the pages are file:// assets
        s.setAllowFileAccessFromFileURLs(true);       // search loads its index from a sibling file
        s.setAllowUniversalAccessFromFileURLs(true);

        web.setWebViewClient(new SiteClient(this, SITE));

        if (saved != null) {
            web.restoreState(saved);
        } else {
            web.loadUrl(START);
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        web.saveState(out);
    }

    @Override
    public void onBackPressed() {
        if (web.canGoBack()) {
            web.goBack();
        } else {
            super.onBackPressed();
        }
    }
}

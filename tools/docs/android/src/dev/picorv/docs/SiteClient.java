package dev.picorv.docs;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.webkit.WebResourceRequest;
import android.webkit.WebView;
import android.webkit.WebViewClient;

/** Keeps navigation inside the documentation site; any other link opens in the browser. */
class SiteClient extends WebViewClient {
    private final Activity activity;
    private final String site;

    SiteClient(Activity activity, String site) {
        this.activity = activity;
        this.site = site;
    }

    @Override
    public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
        String url = request.getUrl().toString();
        if (url.startsWith(site)) {
            return false;                  // inside the site: stay in the WebView
        }
        activity.startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url)));
        return true;                       // anywhere else: the browser
    }
}

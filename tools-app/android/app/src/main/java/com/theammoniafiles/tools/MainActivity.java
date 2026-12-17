package com.theammoniafiles.tools;

import android.os.Bundle;
import androidx.activity.OnBackPressedCallback;
import com.getcapacitor.BridgeActivity;

public class MainActivity extends BridgeActivity {

  @Override
  public void onCreate(Bundle savedInstanceState) {
    registerPlugin(MagnetometerPlugin.class);
    super.onCreate(savedInstanceState);
    // Android 13+ predictive back and targetSdk 36 route the back gesture
    // through OnBackPressedDispatcher, which can bypass a plain
    // onBackPressed() override. Registering a callback keeps the web
    // navigation stack in charge on every Android version.
    getOnBackPressedDispatcher().addCallback(this, new OnBackPressedCallback(true) {
      @Override
      public void handleOnBackPressed() {
        handleBack();
      }
    });
  }

  private void handleBack() {
    if (getBridge() != null && getBridge().getWebView() != null) {
      getBridge().getWebView().evaluateJavascript(
        "window.__tafBack?window.__tafBack():false",
        value -> {
          if (!"true".equals(value)) {
            moveTaskToBack(true);
          }
        }
      );
    } else {
      moveTaskToBack(true);
    }
  }

  @Override
  public void onBackPressed() {
    handleBack();
  }
}

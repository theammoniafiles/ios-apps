package com.theammoniafiles.tools;
import android.os.Bundle;
import com.getcapacitor.BridgeActivity;
public class MainActivity extends BridgeActivity {
  public void onCreate(Bundle savedInstanceState){ registerPlugin(MagnetometerPlugin.class); super.onCreate(savedInstanceState); }
  public void onBackPressed(){
    if(getBridge()!=null && getBridge().getWebView()!=null){
      getBridge().getWebView().evaluateJavascript("window.__tafBack?window.__tafBack():false", value->{
        if(!"true".equals(value)){ moveTaskToBack(true); }
      });
    } else moveTaskToBack(true);
  }
}

package com.theammoniafiles.tools;

import android.content.Context;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

@CapacitorPlugin(name = "Magnetometer")
public class MagnetometerPlugin extends Plugin implements SensorEventListener {

  private SensorManager manager;
  private Sensor sensor;
  // True while the web layer wants readings. handleOnPause unregisters the
  // listener to save battery, and handleOnResume must re-register it, or
  // the Coil Checker goes silently dead after the app is backgrounded and
  // reopened on the same tab (the JS start() only runs on tab open).
  private boolean wanted = false;

  private boolean register() {
    if (manager == null) {
      manager = (SensorManager) getContext().getSystemService(Context.SENSOR_SERVICE);
    }
    if (manager == null) return false;
    if (sensor == null) {
      sensor = manager.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD);
    }
    if (sensor == null) return false;
    manager.unregisterListener(this);
    return manager.registerListener(this, sensor, SensorManager.SENSOR_DELAY_GAME);
  }

  @PluginMethod
  public void start(PluginCall call) {
    if (!register()) {
      wanted = false;
      call.reject("No magnetic field sensor on this device");
      return;
    }
    wanted = true;
    JSObject r = new JSObject();
    r.put("started", true);
    call.resolve(r);
  }

  @PluginMethod
  public void stop(PluginCall call) {
    wanted = false;
    if (manager != null) manager.unregisterListener(this);
    call.resolve();
  }

  @Override
  public void onSensorChanged(SensorEvent e) {
    JSObject r = new JSObject();
    r.put("x", e.values[0]);
    r.put("y", e.values[1]);
    r.put("z", e.values[2]);
    notifyListeners("reading", r);
  }

  @Override
  public void onAccuracyChanged(Sensor s, int a) {}

  @Override
  protected void handleOnPause() {
    if (manager != null) manager.unregisterListener(this);
  }

  @Override
  protected void handleOnResume() {
    if (wanted) register();
  }

  @Override
  protected void handleOnDestroy() {
    wanted = false;
    if (manager != null) manager.unregisterListener(this);
  }
}

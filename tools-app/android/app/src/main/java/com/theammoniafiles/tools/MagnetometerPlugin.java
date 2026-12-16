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
@CapacitorPlugin(name="Magnetometer")
public class MagnetometerPlugin extends Plugin implements SensorEventListener {
  private SensorManager manager; private Sensor sensor;
  @PluginMethod public void start(PluginCall call){
    manager=(SensorManager)getContext().getSystemService(Context.SENSOR_SERVICE);
    sensor=manager==null?null:manager.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD);
    if(sensor==null){ call.reject("No magnetic field sensor on this device"); return; }
    manager.unregisterListener(this);
    boolean ok=manager.registerListener(this,sensor,SensorManager.SENSOR_DELAY_GAME);
    if(!ok){ call.reject("Magnetic field sensor could not start"); return; }
    JSObject r=new JSObject(); r.put("started",true); call.resolve(r);
  }
  @PluginMethod public void stop(PluginCall call){
    if(manager!=null) manager.unregisterListener(this);
    call.resolve();
  }
  public void onSensorChanged(SensorEvent e){
    JSObject r=new JSObject(); r.put("x",e.values[0]); r.put("y",e.values[1]); r.put("z",e.values[2]);
    notifyListeners("reading",r);
  }
  public void onAccuracyChanged(Sensor s,int a){}
  protected void handleOnPause(){ if(manager!=null) manager.unregisterListener(this); }
}

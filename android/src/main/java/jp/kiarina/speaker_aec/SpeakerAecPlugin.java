package jp.kiarina.speaker_aec;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioDeviceCallback;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.os.Process;

import androidx.annotation.NonNull;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Method channel {@code speaker_aec} (Android): the app's one audio output. The
 * voices are mixed by speaker_mixer and written by a thread of its own
 * to an AudioTrack of the app's own; what it writes is AEC3's reference, and
 * the microphone's PCM (recorded by the caller, 48 kHz mono PCM16) is cleaned
 * by the same AEC3. Opens no microphone. Calls run on a background queue: AEC3
 * is too slow for the main thread.
 *
 * The speaker and the communication audio mode are held only while they are
 * used, since that mode takes the volume keys and a Bluetooth headset's music
 * route from every other app: while the caller holds them ({@code hold}, the
 * microphone open) and while a voice sounds, and {@link #IDLE_BLOCKS} after.
 *
 * The output ({@code setEarpiece}, {@code output}): while the exit owns the
 * communication mode it sounds on a headset if one is connected, else on the
 * earpiece if chosen, else on the loudspeaker, and puts that back when
 * something else in the app moves the communication device. While it sounds
 * on the earpiece it holds the proximity wake lock. Each change of the
 * {@code output} map is sent to Dart ({@code output}, on the main thread).
 * The route state is guarded by {@link #speakerLock}; the device listeners run
 * on the main thread.
 */
public class SpeakerAecPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
  static {
    System.loadLibrary("speaker_aec_android");
  }

  private static final int RATE = 48000;
  private static final int VOICES = 4; // MIXER_VOICES
  private static final int BLOCK = 480; // 10 ms
  private static final int IDLE_BLOCKS = 300; // 3 s
  // The route changes after the mode does: what plays at once is cut off.
  private static final int ROUTE_BLOCKS = 60; // 600 ms

  private static native long nativeCreate(int delayMs);
  private static native void nativeDestroy(long handle);
  private static native void nativeSetPrime(long handle, int voice, int samples);
  private static native int nativePush(long handle, int voice, byte[] bytes);
  private static native void nativeFlush(long handle, int voice);
  private static native long nativePending(long handle, int voice);
  private static native void nativeRender(long handle, ByteBuffer direct, int frames);
  private static native byte[] nativeCapture(long handle, byte[] bytes);
  private static native long[] nativeStats(long handle);

  private MethodChannel channel;
  private AudioManager audioManager;
  private long mixer;
  private AudioTrack track;
  private Thread writer;
  private volatile boolean writing;
  private volatile String error = "";
  private int previousMode;
  private boolean ownsMode;
  private boolean communication = true;
  private boolean held;
  private double latencyMs = 80;
  private final Object speakerLock = new Object();

  private Context context;
  private final Handler main = new Handler(Looper.getMainLooper());
  /** The choice ({@code setEarpiece}); kept across start and stop. */
  private boolean earpiece;
  private PowerManager.WakeLock proximity;
  private Map<String, Object> lastOutput;
  private AudioDeviceCallback deviceCallback;
  private AudioManager.OnCommunicationDeviceChangedListener communicationListener;

  @Override
  public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
    context = binding.getApplicationContext();
    audioManager = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
    BinaryMessenger messenger = binding.getBinaryMessenger();
    channel = new MethodChannel(messenger, "speaker_aec", StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue());
    channel.setMethodCallHandler(this);
    synchronized (speakerLock) {
      lastOutput = output();
    }
    deviceCallback = new AudioDeviceCallback() {
      @Override
      public void onAudioDevicesAdded(AudioDeviceInfo[] added) {
        devicesChanged();
      }

      @Override
      public void onAudioDevicesRemoved(AudioDeviceInfo[] removed) {
        devicesChanged();
      }
    };
    audioManager.registerAudioDeviceCallback(deviceCallback, main);
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
      communicationListener = device -> communicationDeviceChanged(device);
      audioManager.addOnCommunicationDeviceChangedListener(main::post, communicationListener);
    }
  }

  @Override
  public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
    channel.setMethodCallHandler(null);
    if (deviceCallback != null) audioManager.unregisterAudioDeviceCallback(deviceCallback);
    deviceCallback = null;
    if (communicationListener != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
      audioManager.removeOnCommunicationDeviceChangedListener(communicationListener);
    }
    communicationListener = null;
    dispose();
    synchronized (speakerLock) {
      setProximity(false);
    }
    main.removeCallbacksAndMessages(null);
  }

  /** Starts the speaker unless it runs. What it plays comes from the mixer. */
  private void startSpeaker() {
    if (writing || mixer == 0) return;
    if (communication) {
      previousMode = audioManager.getMode();
      ownsMode = true;
      audioManager.setMode(AudioManager.MODE_IN_COMMUNICATION);
      routeCommunication();
      updateOutput();
    }
    int minimum = AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
    AudioTrack.Builder builder = new AudioTrack.Builder()
        .setAudioAttributes(new AudioAttributes.Builder()
            .setUsage(communication ? AudioAttributes.USAGE_VOICE_COMMUNICATION : AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build())
        .setAudioFormat(new AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(RATE)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .build())
        .setBufferSizeInBytes(Math.max(minimum, BLOCK * 2 * 4))
        .setTransferMode(AudioTrack.MODE_STREAM);
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY);
    }
    track = builder.build();
    latencyMs = track.getBufferSizeInFrames() * 1000.0 / RATE;
    track.play();
    final long handle = mixer;
    final AudioTrack output = track;
    writing = true;
    writer = new Thread(() -> write(handle, output), "speaker_aec.writer");
    writer.start();
  }

  private static boolean isHeadset(int type) {
    switch (type) {
      case AudioDeviceInfo.TYPE_BLUETOOTH_SCO:
      case AudioDeviceInfo.TYPE_BLE_HEADSET:
      case AudioDeviceInfo.TYPE_WIRED_HEADSET:
      case AudioDeviceInfo.TYPE_WIRED_HEADPHONES:
      case AudioDeviceInfo.TYPE_USB_HEADSET:
        return true;
      default:
        return false;
    }
  }

  /**
   * The headset if there is one, else the earpiece if chosen (and there is
   * one), else the loudspeaker. Below S the speakerphone switch: a wired
   * headset takes the route by itself.
   */
  private AudioDeviceInfo communicationTarget() {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null;
    AudioDeviceInfo speaker = null;
    AudioDeviceInfo builtinEarpiece = null;
    for (AudioDeviceInfo device : audioManager.getAvailableCommunicationDevices()) {
      int type = device.getType();
      if (isHeadset(type)) return device;
      if (type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER) speaker = device;
      if (type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE) builtinEarpiece = device;
    }
    return earpiece && builtinEarpiece != null ? builtinEarpiece : speaker;
  }

  private void routeCommunication() {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
      audioManager.setSpeakerphoneOn(!(earpiece && hasEarpiece()));
      return;
    }
    AudioDeviceInfo target = communicationTarget();
    if (target != null) audioManager.setCommunicationDevice(target);
  }

  private boolean hasEarpiece() {
    for (AudioDeviceInfo device : audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
      if (device.getType() == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE) return true;
    }
    return false;
  }

  private boolean headsetConnected() {
    for (AudioDeviceInfo device : audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
      if (isHeadset(device.getType())) return true;
    }
    return false;
  }

  /** The {@code output} map: where it sounds (or would once it plays). */
  private Map<String, Object> output() {
    boolean has = hasEarpiece();
    String route;
    if (headsetConnected()) {
      route = "headset";
    } else if (earpiece && has && !(mixer != 0 && !communication)) {
      route = "earpiece";
    } else {
      route = "speaker";
    }
    Map<String, Object> m = new HashMap<>();
    m.put("route", route);
    m.put("earpiece", earpiece);
    m.put("hasEarpiece", has);
    return m;
  }

  /** Whether the exit owns the mode and actually sounds on the earpiece. */
  private boolean onEarpiece(Map<String, Object> output) {
    if (!ownsMode || !"earpiece".equals(output.get("route"))) return false;
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true;
    AudioDeviceInfo current = audioManager.getCommunicationDevice();
    return current != null && current.getType() == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE;
  }

  private void setProximity(boolean on) {
    if (on) {
      if (proximity == null) {
        PowerManager power = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
        if (power == null || !power.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) return;
        proximity = power.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "speaker_aec:earpiece");
        proximity.setReferenceCounted(false);
      }
      if (!proximity.isHeld()) proximity.acquire();
    } else if (proximity != null && proximity.isHeld()) {
      proximity.release();
    }
  }

  /**
   * Holds the proximity wake lock only while it sounds on the earpiece, and
   * tells Dart when the output map changed. Call with {@link #speakerLock}.
   */
  private void updateOutput() {
    Map<String, Object> m = output();
    setProximity(onEarpiece(m));
    if (m.equals(lastOutput)) return;
    lastOutput = m;
    final Map<String, Object> sent = new HashMap<>(m);
    main.post(() -> {
      if (channel != null) channel.invokeMethod("output", sent);
    });
  }

  /** A headset connected or gone (main thread). */
  private void devicesChanged() {
    synchronized (speakerLock) {
      if (ownsMode) routeCommunication();
      updateOutput();
    }
  }

  /**
   * The communication device moved (main thread, S and later): if something
   * else moved it while the exit owns the mode, put it back.
   */
  private void communicationDeviceChanged(AudioDeviceInfo device) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return;
    synchronized (speakerLock) {
      if (ownsMode) {
        AudioDeviceInfo target = communicationTarget();
        if (target != null && (device == null || device.getId() != target.getId())) {
          audioManager.setCommunicationDevice(target);
          return; // its own change comes back here
        }
      }
      updateOutput();
    }
  }

  private boolean anyPending(long handle) {
    for (int voice = 0; voice < VOICES; voice++) {
      if (nativePending(handle, voice) > 0) return true;
    }
    return false;
  }

  private void write(long handle, AudioTrack output) {
    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
    ByteBuffer block = ByteBuffer.allocateDirect(BLOCK * 2).order(ByteOrder.LITTLE_ENDIAN);
    int idle = 0;
    int routing = ROUTE_BLOCKS;
    while (writing) {
      if (routing > 0) {
        routing--;
        block.position(0);
        block.put(new byte[BLOCK * 2]);
      } else {
        nativeRender(handle, block, BLOCK);
      }
      block.position(0).limit(BLOCK * 2);
      int written = output.write(block, BLOCK * 2, AudioTrack.WRITE_BLOCKING);
      if (written < 0) {
        error = "the speaker stopped: " + written;
        return;
      }
      idle = held || anyPending(handle) ? 0 : idle + 1;
      if (idle >= IDLE_BLOCKS) {
        synchronized (speakerLock) {
          if (!held && !anyPending(handle)) {
            writing = false;
            releaseSpeaker();
            return;
          }
        }
        idle = 0;
      }
    }
  }

  private void releaseSpeaker() {
    if (track != null) {
      track.stop();
      track.release();
      track = null;
    }
    if (ownsMode) {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) audioManager.clearCommunicationDevice();
      audioManager.setMode(previousMode);
      ownsMode = false;
    }
    updateOutput();
  }

  private void dispose() {
    writing = false;
    if (writer != null) {
      try {
        writer.join(500);
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
      }
      writer = null;
    }
    synchronized (speakerLock) {
      releaseSpeaker();
    }
    held = false;
    if (mixer != 0) nativeDestroy(mixer);
    mixer = 0;
  }

  private Map<String, Object> device() {
    Map<String, Object> m = new HashMap<>();
    AudioDeviceInfo routed = track == null ? null : track.getRoutedDevice();
    m.put("device", routed == null ? "" : String.valueOf(routed.getProductName()));
    m.put("deviceType", routed == null ? 0 : routed.getType());
    m.put("latencyMs", latencyMs);
    m.put("sampleRate", track == null ? 0 : track.getSampleRate());
    m.put("channels", track == null ? 0 : track.getChannelCount());
    return m;
  }

  private Map<String, Object> stats() {
    Map<String, Object> m = device();
    m.put("running", track != null && track.getPlayState() == AudioTrack.PLAYSTATE_PLAYING);
    m.put("error", error);
    m.put("speakerUnderruns", track == null ? 0 : track.getUnderrunCount());
    m.put("audioMode", audioManager.getMode());
    if (mixer != 0) {
      long[] s = nativeStats(mixer);
      m.put("rendered", s[0]);
      m.put("audible", s[1]);
      m.put("clipped", s[2]);
      m.put("referenceBlocks", s[3]);
      m.put("referenceDropped", s[4]);
      m.put("captured", s[5]);
      m.put("dspErrors", s[6]);
      List<Map<String, Object>> voices = new ArrayList<>();
      for (int i = 7; i + 6 < s.length; i += 7) {
        Map<String, Object> v = new HashMap<>();
        v.put("queued", s[i]);
        v.put("pushed", s[i + 1]);
        v.put("played", s[i + 2]);
        v.put("underflow", s[i + 3]);
        v.put("overflow", s[i + 4]);
        v.put("primed", s[i + 5] != 0);
        voices.add(v);
      }
      m.put("voices", voices);
    }
    return m;
  }

  @Override
  public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
    try {
      handle(call, result);
    } catch (Exception e) {
      result.error("speaker_aec", e.toString(), null);
    }
  }

  private void handle(MethodCall call, MethodChannel.Result result) {
    switch (call.method) {
      case "start": {
        dispose();
        Integer delayMs = call.argument("delayMs");
        error = "";
        mixer = nativeCreate(delayMs == null ? 80 : delayMs);
        if (mixer == 0) {
          result.error("speaker_aec", "AEC3 could not be created", null);
          return;
        }
        communication = !Boolean.FALSE.equals(call.argument("communication"));
        result.success(device());
        return;
      }
      case "stop":
        dispose();
        result.success(null);
        return;
      case "setEarpiece":
        synchronized (speakerLock) {
          earpiece = Boolean.TRUE.equals(call.argument("on"));
          if (ownsMode) routeCommunication();
          updateOutput();
        }
        result.success(null);
        return;
      case "output":
        synchronized (speakerLock) {
          result.success(output());
        }
        return;
      default:
        break;
    }
    if (mixer == 0) {
      result.error("speaker_aec", "start first", null);
      return;
    }
    Integer voiceArgument = call.argument("voice");
    int voice = voiceArgument == null ? 0 : voiceArgument;
    switch (call.method) {
      case "hold":
        synchronized (speakerLock) {
          held = Boolean.TRUE.equals(call.argument("on"));
          if (held) startSpeaker();
        }
        result.success(null);
        return;
      case "stats":
        result.success(stats());
        return;
      case "flush":
        nativeFlush(mixer, voice);
        result.success(null);
        return;
      case "pending":
        result.success(nativePending(mixer, voice));
        return;
      case "prime": {
        Integer samples = call.argument("samples");
        nativeSetPrime(mixer, voice, samples == null ? 0 : samples);
        result.success(null);
        return;
      }
      case "push": {
        byte[] bytes = call.argument("bytes");
        if (bytes == null || bytes.length % 2 != 0) {
          result.error("speaker_aec", "expected PCM16 bytes", null);
        } else if (nativePush(mixer, voice, bytes) != 0) {
          result.error("speaker_aec", "no such voice", null);
        } else {
          synchronized (speakerLock) {
            startSpeaker();
          }
          result.success(null);
        }
        return;
      }
      case "capture": {
        byte[] bytes = call.argument("bytes");
        if (bytes == null || bytes.length % 2 != 0) {
          result.error("speaker_aec", "expected PCM16 bytes", null);
        } else {
          result.success(nativeCapture(mixer, bytes));
        }
        return;
      }
      default:
        result.notImplemented();
    }
  }
}

package com.simrelay.gateway;
import com.simrelay.gateway.IShizukuCaptureCallback;
interface IShizukuCapture {
    void startCapture(IShizukuCaptureCallback callback);
    void setCallActive(boolean active);
    void stopCapture();
    // Shizuku UserService destroy transaction (16777114 in AIDL).
    void destroy() = 16777114;
}

package com.simrelay.gateway;
import com.simrelay.gateway.IShizukuCaptureCallback;
interface IShizukuCapture {
    void startCapture(IShizukuCaptureCallback callback) = 1;
    void setCallActive(boolean active) = 2;
    void stopCapture() = 3;
    // Shizuku UserService destroy transaction.
    void destroy() = 16777114;
}

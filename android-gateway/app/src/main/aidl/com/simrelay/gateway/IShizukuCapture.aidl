package com.simrelay.gateway;
import com.simrelay.gateway.IShizukuCaptureCallback;
interface IShizukuCapture {
    void startCapture(IShizukuCaptureCallback callback) = 1;
    void setCallActive(boolean active) = 2;
    void stopCapture() = 3;
    void testCapture(IShizukuCaptureCallback callback) = 4;
    boolean playUplink(in byte[] frame) = 5;
    String uplinkStatus() = 6;
    String setGatewaySilent(boolean silent) = 7;
    String silenceStatus() = 8;
    // Shizuku UserService destroy transaction.
    void destroy() = 16777114;
}

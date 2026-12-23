package com.simrelay.gateway;
oneway interface IShizukuCaptureCallback {
    void onFrame(in byte[] frame);
    void onDiag(String line);
}

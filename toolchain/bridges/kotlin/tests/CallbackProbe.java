import dev.tsukuyomi.bridge.TkyJniCallback;

public final class CallbackProbe implements TkyJniCallback {
    public int calls;
    public long slab;
    public boolean fail;
    private void record() {
        ++calls;
        if (fail) throw new IllegalStateException("callback failure");
    }
    public void onOkInt(long value) { record(); }
    public void onOkString(String value) { record(); }
    public void onOkSlab(long handle) { record(); slab = handle; }
    public void onError(int tag, String message) { record(); }
    public void onCancel() { record(); }
}

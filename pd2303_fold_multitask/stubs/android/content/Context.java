package android.content;
public abstract class Context {
    public static final String KEYGUARD_SERVICE = "keyguard";
    public abstract Object getSystemService(String name);
}

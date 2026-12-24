package android.media.audiofx;

public class Equalizer {
    public Equalizer(int priority, int audioSession) {}
    public short getNumberOfBands() { return 0; }
    public short[] getBandLevelRange() { return new short[2]; }
    public void setBandLevel(short band, short level) {}
    public int setEnabled(boolean enabled) { return 0; }
    public boolean getEnabled() { return false; }
    public void release() {}
}

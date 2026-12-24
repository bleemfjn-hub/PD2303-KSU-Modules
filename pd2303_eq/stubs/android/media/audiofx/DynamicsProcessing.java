package android.media.audiofx;

public class DynamicsProcessing {
    public DynamicsProcessing(int priority, int audioSession, Config cfg) {}
    public int setEnabled(boolean enabled) { return 0; }
    public boolean getEnabled() { return false; }
    public void release() {}
    public void setInputGainAllChannelsTo(float inputGain) {}
    public void setInputGainbyChannel(int channelIndex, float inputGain) {}
    public void setPreEqAllChannelsTo(Eq preEq) {}
    public void setMbcAllChannelsTo(Mbc mbc) {}
    public void setLimiterAllChannelsTo(Limiter limiter) {}

    public static final class Config {
        public static final class Builder {
            public Builder(int variant, int channelCount, boolean preEqInUse, int preEqBandCount,
                           boolean mbcInUse, int mbcBandCount, boolean postEqInUse, int postEqBandCount,
                           boolean limiterInUse) {}
            public Config build() { return new Config(); }
        }
    }

    public static final class Eq {
        public Eq(boolean inUse, boolean enabled, int bandCount) {}
        public void setBand(int index, EqBand band) {}
    }

    public static final class EqBand {
        public EqBand(boolean enabled, float cutoffFrequency, float gain) {}
    }

    public static final class Mbc {
        public Mbc(boolean inUse, boolean enabled, int bandCount) {}
        public void setBand(int index, MbcBand band) {}
    }

    public static final class MbcBand {
        public MbcBand(boolean enabled, float cutoffFrequency, float attackTime, float releaseTime,
                       float ratio, float threshold, float kneeWidth, float noiseGateThreshold,
                       float expanderRatio, float preGain, float postGain) {}
    }

    public static final class Limiter {
        public Limiter(boolean inUse, boolean enabled, int linkGroup, float attackTime,
                       float releaseTime, float ratio, float threshold, float postGain) {}
    }
}

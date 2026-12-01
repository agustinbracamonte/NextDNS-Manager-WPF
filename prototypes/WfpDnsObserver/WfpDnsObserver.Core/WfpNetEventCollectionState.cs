namespace WfpDnsObserver.Core;

public enum WfpNetEventCollectionState
{
    Unknown,
    Disabled,
    Enabled
}

public static class WfpNetEventCollectionStateDecoder
{
    public const uint FwpUint32Type = 3;

    public static WfpNetEventCollectionState Decode(uint dataType, uint value)
    {
        if (dataType != FwpUint32Type)
            return WfpNetEventCollectionState.Unknown;

        return value switch
        {
            0 => WfpNetEventCollectionState.Disabled,
            1 => WfpNetEventCollectionState.Enabled,
            _ => WfpNetEventCollectionState.Unknown
        };
    }
}

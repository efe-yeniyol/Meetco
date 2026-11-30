namespace Meetco.Core.OpenAI;

/// <summary>Network configuration for the OpenAI API. Never contains credentials.</summary>
public sealed record OpenAIConfiguration(Uri BaseUrl, TimeSpan RequestTimeout)
{
    public static readonly Uri DefaultBaseUrl = new("https://api.openai.com/v1");

    public static OpenAIConfiguration From(string? rawBaseUrl) =>
        new(ValidatedBaseUrl(rawBaseUrl ?? "") ?? DefaultBaseUrl, TimeSpan.FromSeconds(60));

    /// <summary>Configuration of an assistant provider. Local models can take a while to load on the first request.</summary>
    public static OpenAIConfiguration For(Models.AssistantProvider provider, string? rawBaseUrl) =>
        new(ValidatedBaseUrl(rawBaseUrl ?? "") ?? Models.AssistantProviderInfo.DefaultBaseUrl(provider),
            TimeSpan.FromSeconds(Models.AssistantProviderInfo.IsLocal(provider) ? 120 : 60));

    public static Uri? ValidatedBaseUrl(string raw) => BaseUrlProblem(raw) is null ? new Uri(raw.Trim()) : null;

    /// <summary>
    /// Why a base URL can't be used (it then falls back to the default), or null when it is fine.
    /// Plain http:// (and ws://) would send the API key and transcript unencrypted, so like the macOS
    /// app (ATS local networking) it is only allowed for addresses on this computer or the local network.
    /// </summary>
    public static string? BaseUrlProblem(string raw)
    {
        raw = raw.Trim();
        if (raw.Length == 0 || !Uri.TryCreate(raw, UriKind.Absolute, out var url)) return "Invalid URL";
        if (url.Scheme != Uri.UriSchemeHttps && url.Scheme != Uri.UriSchemeHttp) return "Invalid URL";
        if (string.IsNullOrEmpty(url.Host)) return "Invalid URL";
        if (url.Scheme == Uri.UriSchemeHttp && !IsLocalNetworkHost(url)) return "http:// is only allowed for local addresses (localhost, .local or a private network); use https://";
        return null;
    }

    /// <summary>Loopback, mDNS (.local), single-label names, private IPv4 and IPv6 link-local/unique-local addresses.</summary>
    public static bool IsLocalNetworkHost(Uri url)
    {
        if (url.IsLoopback) return true;
        var host = url.IdnHost.TrimEnd('.');
        if (System.Net.IPAddress.TryParse(host.Trim('[', ']'), out var address))
        {
            if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
            if (System.Net.IPAddress.IsLoopback(address)) return true;
            if (address.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork)
            {
                var bytes = address.GetAddressBytes();
                return bytes[0] == 10
                    || (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31)
                    || (bytes[0] == 192 && bytes[1] == 168);
            }
            return address.IsIPv6LinkLocal || address.IsIPv6UniqueLocal;
        }
        return host.EndsWith(".local", StringComparison.OrdinalIgnoreCase) || (host.Length > 0 && !host.Contains('.'));
    }

    /// <summary>Joins a relative API path onto the base URL (keeping the base path such as /v1).</summary>
    public Uri Endpoint(string path) => new(BaseUrl.AbsoluteUri.TrimEnd('/') + "/" + path.TrimStart('/'));
}

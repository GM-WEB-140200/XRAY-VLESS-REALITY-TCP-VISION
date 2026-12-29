.outbounds[]? |
select(.tag == $tag) |
if .protocol == "masque" then
  ((.settings.address | type == "string" and length > 0)
    and (.settings.port == 443)
    and (.settings.remoteDNS | type == "array" and length > 0)
    and (.streamSettings.network == "masque")
    and (.streamSettings.security == "tls")
    and (.streamSettings.tlsSettings.serverName | type == "string" and length > 0)
    and (.streamSettings.tlsSettings.alpn == ["h2"])
    and (.streamSettings.tlsSettings.allowInsecure != true)
    and (.streamSettings.tlsSettings.insecure != true)
    and (.streamSettings.tlsSettings.skipCertVerify != true)
    and (.streamSettings.masqueSettings.warp.privateKey | type == "string" and contains("BEGIN PRIVATE KEY"))
    and (.streamSettings.masqueSettings.warp.publicKey | type == "string" and contains("BEGIN PUBLIC KEY"))
    and (.streamSettings.masqueSettings.warp.address | type == "array" and length > 0))
elif .protocol == "wireguard" then
  (.settings.noKernelTun == true
    and (.settings.secretKey | type == "string" and length > 0)
    and (.settings.peers | type == "array" and length > 0))
else false end

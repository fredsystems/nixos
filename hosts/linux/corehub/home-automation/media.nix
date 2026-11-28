# The Apple TV (owner, 2026-11-28), a media player and remote through the
# official apple_tv integration. Home Assistant discovers it on the LAN, and
# pairing needs the PIN the TV shows, so the entry is made by hand, once, in
# Settings > Devices & Services; keepDomains stops the reconciler pruning it
# as undeclared.
{
  services.home-assistant.extraComponents = [ "apple_tv" ];

  services.home-assistant-reconciler.keepDomains = [ "apple_tv" ];
}

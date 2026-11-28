# Tuya devices (Smart Life / Tuya Smart app) through the official tuya
# integration: the cat's litter box (owner, 2026-11-28). Signing in takes the
# app's user code and then scanning a QR code with the app, so the entry is
# made by hand, once, in Settings > Devices & Services; keepDomains stops the
# reconciler pruning it as undeclared.
{
  services.home-assistant.extraComponents = [ "tuya" ];

  services.home-assistant-reconciler.keepDomains = [ "tuya" ];
}

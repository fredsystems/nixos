_: {
  catppuccin = {
    enable = true;
    flavor = "mocha";
    accent = "mauve";
    # Enrols every port catppuccin supports and silences the "catppuccin/nix
    # will soon auto enroll ports" warning.
    autoEnable = true;
  };
}

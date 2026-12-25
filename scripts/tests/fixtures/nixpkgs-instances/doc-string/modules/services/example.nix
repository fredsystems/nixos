{ lib, ... }:
{
  options.services.example.pkgs = lib.mkOption {
    type = lib.types.raw;
    defaultText = lib.literalExpression "import inputs.nixpkgs { }";
    description = "Where this service's packages come from.";
  };
}

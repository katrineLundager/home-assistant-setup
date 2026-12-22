{ buildHomeAssistantComponent, fetchFromGitHub }:

buildHomeAssistantComponent rec {
  owner = "cygnusb";
  domain = "smart_battery_pilot";
  version = "1.8.0";

  src = fetchFromGitHub {
    owner = "cygnusb";
    repo = "ha-smart-battery-pilot";
    rev = "v${version}";
    sha256 = "sha256-8Si31sicv6DcQpnAep41+HK4FmNXrubWG7xZlTRq24A=";
  };
}

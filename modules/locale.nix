{pkgs-upcoming, ...}: {
  time.timeZone = "Asia/Tokyo";
  environment.systemPackages = with pkgs-upcoming; [
    nkf
    libiconvReal
  ];
}

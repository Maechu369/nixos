{ ... }: {
  # Enable the X11 windowing system.
  # You can disable this if you're only using the Wayland session.
  services.xserver.enable = true;

  # Enable the KDE Plasma Desktop Environment.
  services.displayManager.sddm.enable = true;
  services.desktopManager.plasma6.enable = true;

  # plasma6 モジュールが programs.kde-pim.enable = mkDefault true を設定し、
  # KMail / Kontact / Merkuro が入る。メールは Thunderbird を使うので KDE PIM 一式を無効化。
  # kate / kwrite (kdePackages.kate) や kwriteconfig6 (kconfig) / kwrited (plasma-workspace)
  # は kde-pim とは無関係なので残る。
  programs.kde-pim.enable = false;
  # programs.kde-pim.kmail = false; # kontact / merkuro まで消したくない場合はこれだけ
}

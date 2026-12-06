{ username, ... }:
{
  # pi の 1 ターン完了をスマホ (Discord incoming webhook) へ届ける URL。
  # secrets/secret.yaml の discord-webhook キー。sops-nix が平文にしてユーザーに読ませる。
  # notify.sh (component/home/tmux) が実行時に読む / git にも tmux の表示にも出さない。
  sops.secrets."discord-webhook" = {
    sopsFile = ../../secrets/secret.yaml;
    path = "/run/secrets/discord-webhook";
    owner = username;
    group = "users";
    mode = "0400";
  };
}

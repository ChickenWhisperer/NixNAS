# Lets a NixOS config import this whole repo straight from GitHub:
#
#   imports = [ (builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz") ];
#
# The module itself is in nixnas/.
{
  imports = [ ./nixnas ];
}

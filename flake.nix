{
  description = "Shared launcher and agent tools for Claude Code, Codex and Pi";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/7c8764b7c7b09b34f632464276218ef9090eaa11";
    nixpkgs-claude.url = "github:NixOS/nixpkgs/46f08df550251a3c0ba75ddf2e75eef73ca147de";
    nixpkgs-codex.url = "github:NixOS/nixpkgs/46f08df550251a3c0ba75ddf2e75eef73ca147de";
    nixpkgs-pi.url = "github:NixOS/nixpkgs/46f08df550251a3c0ba75ddf2e75eef73ca147de";
  };

  outputs = inputs@{
    self, nixpkgs, nixpkgs-claude, nixpkgs-codex, nixpkgs-pi, ...
  }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      packagesFor = system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          };
          claudePkgs = import nixpkgs-claude {
            inherit system;
            config.allowUnfree = true;
          };
          codexPkgs = import nixpkgs-codex {
            inherit system;
            config.allowUnfree = true;
          };
          piPkgs = import nixpkgs-pi { inherit system; };
          codex = codexPkgs.codex;
          # nixpkgs narrows the cert store to system; restore the upstream
          # bundled,system default. The human's own value still wins.
          claudeCode = pkgs.symlinkJoin {
            name = "claude-code-cert-store";
            paths = [ claudePkgs.claude-code ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              wrapProgram "$out/bin/claude" \
                --set-default CLAUDE_CODE_CERT_STORE bundled,system
            '';
          };
          runtimeInputs = [
            pkgs.bash
            pkgs.coreutils
            pkgs.git
            pkgs.jq
            pkgs.python3
            pkgs.kitty
            pkgs.ripgrep
            pkgs.fd
            claudeCode
            codex
            piPkgs.pi-coding-agent
          ];
          crew = pkgs.stdenvNoCC.mkDerivation {
            pname = "crew";
            version = "1.0.0";
            src = self;
            nativeBuildInputs = [ pkgs.makeWrapper ];
            dontBuild = true;
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/bin" "$out/libexec" "$out/share/crew"
              cp bin/crew "$out/libexec/crew"
              cp bin/crew-nodes "$out/libexec/crew-nodes"
              cp -R core "$out/share/crew/core"
              cp -R skills "$out/share/crew/skills"
              cp -R claude/. "$out/share/crew/claude-plugin/"
              mkdir -p "$out/share/crew/claude-plugin/skills"
              cp -R skills/. "$out/share/crew/claude-plugin/skills/"
              makeWrapper "$out/libexec/crew" "$out/bin/crew" \
                --prefix PATH : "${pkgs.lib.makeBinPath runtimeInputs}" \
                --set CREW_BIN "$out/bin/crew" \
                --set CREW_CORE_INSTRUCTIONS \
                "$out/share/crew/core/instructions.md" \
                --set CREW_SKILLS "$out/share/crew/skills" \
                --set CREW_PLUGIN "$out/share/crew/claude-plugin"
              makeWrapper "$out/libexec/crew-nodes" "$out/bin/crew-nodes" \
                --prefix PATH : "${pkgs.lib.makeBinPath runtimeInputs}" \
                --set CREW_NODES_SCRIPT \
                "$out/share/crew/skills/nodes/scripts/nodes.sh"
              runHook postInstall
            '';
          };
          launcherCheck = pkgs.runCommand "crew-launcher-check" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.git
              pkgs.jq
              pkgs.python3
              pkgs.nodejs
              pkgs.shellcheck
            ];
          } ''
            mkdir -p source
            cp -R ${self}/. source/
            chmod -R u+w source
            cd source
            export PYTHONDONTWRITEBYTECODE=1
            python3 -m unittest discover \
              -s tests -p '*_test.py' -v
            mapfile -t shell_scripts < <(
              find skills -type f -path '*/scripts/*.sh' \
                -print 2>/dev/null
            )
            shellcheck bin/crew bin/crew-nodes tests/live/compat_live.sh \
              "''${shell_scripts[@]}"
            touch "$out"
          '';
          compat = pkgs.writeShellScriptBin "crew-compat" ''
            export PATH="${pkgs.lib.makeBinPath runtimeInputs}:$PATH"
            exec ${pkgs.bash}/bin/bash ${self}/tests/live/compat_live.sh "$@"
          '';
          versionCheck = pkgs.runCommand "crew-versions-check" { } ''
            test -x ${crew}/bin/crew
            test -x ${crew}/bin/crew-nodes
            ${claudeCode}/bin/claude --version
            ${codex}/bin/codex --version
            ${piPkgs.pi-coding-agent}/bin/pi --version
            touch "$out"
          '';
          certStoreCheck = pkgs.runCommand "claude-cert-store-check" { } ''
            grep -F "CLAUDE_CODE_CERT_STORE-'bundled,system'" \
              ${claudeCode}/bin/claude
            grep -F "${claudeCode}/bin" ${crew}/bin/crew
            touch "$out"
          '';
        in
        {
          packages.default = crew;
          packages.crew = crew;
          checks.launcher = launcherCheck;
          checks.claude-cert-store = certStoreCheck;
          checks.versions = versionCheck;
          apps.compat = {
            type = "app";
            program = "${compat}/bin/crew-compat";
          };
        };
    in
    {
      packages = forAllSystems (system: (packagesFor system).packages);
      apps = forAllSystems (system: (packagesFor system).apps);
      checks = forAllSystems (system: (packagesFor system).checks);
      devShells = forAllSystems (system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          };
          piPkgs = import nixpkgs-pi { inherit system; };
        in {
          default = pkgs.mkShell {
            packages = with pkgs; [
              kitty
              jq
              python3
              shellcheck
              bash
              coreutils
              piPkgs.pi-coding-agent
            ];
          };
        });
    };
}

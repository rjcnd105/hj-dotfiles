{
  config,
  lib,
  pkgs,
  myOptions,
  ...
}:
let
  # Nix path — store로 복사되어 pure evaluation에서 builtins.readDir 가능
  storeBasePath = ../files + "/${myOptions.filesHost}";
  # String path — 실제 파일시스템 경로, mkOutOfStoreSymlink 대상 (GitOps 호스트는 null)
  outOfStoreBasePath =
    if myOptions.absoluteProjectPath == null then
      null
    else
      myOptions.absoluteProjectPath + "/files/${myOptions.filesHost}";

  mkOutOfStoreLinkTree =
    {
      storeScanPath,
      outOfStoreLinkPath,
      relPath ? null,
    }:
    let
      currentScanPath = if relPath == null then storeScanPath else storeScanPath + "/${relPath}";
    in
    lib.foldlAttrs (
      acc: entryName: entryType:
      let
        childPath = if relPath == null then entryName else "${relPath}/${entryName}";
        scanEntry = storeScanPath + "/${childPath}";
        linkTarget = "${outOfStoreLinkPath}/${childPath}";
        isWholeDirLink = entryType == "directory" && builtins.pathExists (scanEntry + "/.manual-link");
      in
      if entryType == "symlink" then
        acc
      else if isWholeDirLink then
        acc
        // {
          "${childPath}" = {
            source = config.lib.file.mkOutOfStoreSymlink linkTarget;
            # 충돌 검사만 건너뜀. 실제 디렉토리는 backupFileExtension이 옮긴 뒤 링크로 대체
            force = true;
          };
        }
      else if entryType == "directory" then
        acc
        // mkOutOfStoreLinkTree {
          inherit storeScanPath outOfStoreLinkPath;
          relPath = childPath;
        }
      else
        acc
        // {
          "${childPath}" = {
            source = config.lib.file.mkOutOfStoreSymlink linkTarget;
            force = true;
          };
        }
    ) { } (builtins.readDir currentScanPath);

  # 로그인 직후 macOS가 Ghostty를 다시 열 때 암호화된 Nix Store 볼륨은 아직 마운트 전일 수 있다.
  # home.file 링크는 /nix/store를 거치므로 그 순간 끊겨 Ghostty가 설정 없이 기본 셸(zsh)로 뜬다.
  # Ghostty가 읽는 설정과 command wrapper만 store를 거치지 않고 repo 파일을 직접 가리키게 한다.
  ghosttyDirectLinks =
    lib.optionals
      (
        pkgs.stdenv.hostPlatform.isDarwin
        && outOfStoreBasePath != null
        && builtins.pathExists (storeBasePath + "/.config/ghostty/config.ghostty")
      )
      [
        ".config/ghostty/config.ghostty"
        ".config/ghostty/ghostty-nix-env.sh"
      ];

  # Raycast도 로그인 직후 자동 실행되어 Script Commands 폴더를 읽는다. 파일별 store 링크는
  # 같은 이유로 끊길 수 있고, Raycast가 링크된 파일을 목록에 못 올리는 경우도 있다.
  # scripts 폴더만 repo를 1단계로 가리키게 한다. ~/.config/raycast 자체와 Raycast가 쓰는
  # ai·extensions·node-compile-cache는 건드리지 않고, 옆의 공개 템플릿은 기존처럼 파일별로 링크한다.
  # 사내 값이 든 .mise.toml·quicklinks.json·snippets.json은 gitignored라 flake source와 store에 없다.
  raycastScriptsDir = ".config/raycast/scripts";
  raycastScriptsDirectLink =
    pkgs.stdenv.hostPlatform.isDarwin
    && outOfStoreBasePath != null
    && builtins.pathExists (storeBasePath + "/${raycastScriptsDir}");

  # GitOps 호스트(projectPath == null)는 /etc/nixos 체크아웃 대신 store 링크를 쓴다.
  # Claude/Codex가 런타임에 덮어쓰는 settings.json·config.toml은 읽기 전용 링크에서 뺀다.
  gitopsStorePaths = [
    ".bashrc"
    ".config/git/.gitignore_global"
    ".config/helix/config.toml"
    ".config/jj/config.toml"
    ".config/lazygit/config.yml"
    ".config/fish/user-functions.fish"
    ".claude/agents"
    ".claude/hooks"
    ".claude/rules/claude-harness.md"
    ".claude/rules/pstack-models.md"
    ".claude/skills"
    ".agents/pstack-models.md"
    ".agents/skills"
    ".codex/AGENTS.md"
  ];

  # .claude/rules/personal-agent-guide.md는 저장소 안에서 ../../.skillshare/… 상대 링크라
  # 디렉터리 전체를 store에 복사하면 store 바깥을 가리켜 끊어진다. 원본 파일을 직접 매핑한다.
  gitopsStoreAliases = {
    ".claude/rules/personal-agent-guide.md" = ".skillshare/extras/agent-guide/AGENTS.md";
  };

  mkGitopsStoreFiles =
    builtins.listToAttrs (
      map (relPath: {
        name = relPath;
        value = {
          source = storeBasePath + "/${relPath}";
          force = true;
        };
      }) (builtins.filter (relPath: builtins.pathExists (storeBasePath + "/${relPath}")) gitopsStorePaths)
    )
    //
      lib.mapAttrs
        (_dst: src: {
          source = storeBasePath + "/${src}";
          force = true;
        })
        (lib.filterAttrs (_dst: src: builtins.pathExists (storeBasePath + "/${src}")) gitopsStoreAliases);

  parentDirsOf =
    relPath:
    let
      dirParts = lib.init (lib.splitString "/" relPath);
    in
    lib.genList (i: lib.concatStringsSep "/" (lib.take (i + 1) dirParts)) (builtins.length dirParts);

  gitopsParentDirs = lib.unique (lib.concatMap parentDirsOf (builtins.attrNames mkGitopsStoreFiles));
in
{
  home.preferXdgDirectories = true;
  xdg.enable = true;

  # .skillshare/는 files/workspace를 루트로 쓰는 skillshare 프로젝트다. ~/에 링크하면
  # ~에서 실행한 skillshare가 ~를 두 번째 프로젝트로 잡는다.
  # .pi/는 skillshare가 쓰는 Pi project 출력이다. homes/workspace/pi.nix가
  # ~/.pi/agent/로 연결하므로 ~/.pi/에 프로젝트 설정으로 다시 링크하지 않는다.
  home.file =
    if outOfStoreBasePath == null then
      mkGitopsStoreFiles
    else
      lib.filterAttrs
        (
          name: _:
          !lib.hasPrefix ".skillshare/" name
          && !lib.hasPrefix ".pi/" name
          && !lib.hasPrefix ".config/pi/" name
          && name != ".gitignore"
          && name != raycastScriptsDir
          && !lib.hasPrefix "${raycastScriptsDir}/" name
        )
        (
          removeAttrs (mkOutOfStoreLinkTree {
            storeScanPath = storeBasePath;
            outOfStoreLinkPath = outOfStoreBasePath;
          }) ghosttyDirectLinks
        );

  # 디렉터리 통째 링크(.claude/rules, .agents 등)를 내부 파일 개별 링크로 바꿀 때
  # Home Manager의 cleanup은 새 세대에 같은 이름의 디렉터리가 있으면 옛 심볼릭 링크를 지우지 않는다.
  # 옛 세대가 GC된 뒤에는 깨진 심볼릭 링크가 남아 linkGeneration의 mkdir/ln이 실패하므로
  # GitOps 파일의 상위 디렉터리 자리에 남아 있는 Home Manager 심볼릭 링크만 먼저 치운다.
  home.activation.pruneStaleGitopsDirLinks =
    lib.mkIf (outOfStoreBasePath == null && gitopsParentDirs != [ ])
      (
        lib.hm.dag.entryBetween [ "linkGeneration" ] [ "writeBoundary" ] ''
          hmStoreRoot="$(readlink -e ${lib.escapeShellArg builtins.storeDir} || printf '%s' ${lib.escapeShellArg builtins.storeDir})"
          hmStoreFilesPattern="$hmStoreRoot/*-home-manager-files/*"
          homeDir=${lib.escapeShellArg config.home.homeDirectory}
          for relDir in ${lib.concatMapStringsSep " " lib.escapeShellArg gitopsParentDirs}; do
            targetDir="$homeDir/$relDir"
            if [ -L "$targetDir" ]; then
              linkTarget="$(readlink "$targetDir" || true)"
              case "$linkTarget" in
                $hmStoreFilesPattern)
                  verboseEcho "Removing stale Home Manager directory symlink: $targetDir -> $linkTarget"
                  run rm "$targetDir"
                  ;;
              esac
            fi
          done
        ''
      );

  home.activation.linkGhosttyDirect = lib.mkIf (ghosttyDirectLinks != [ ]) (
    lib.hm.dag.entryAfter [ "linkGeneration" ] (
      lib.concatMapStrings (
        relPath:
        let
          targetPath = "${config.home.homeDirectory}/${relPath}";
        in
        ''
          run mkdir -p ${lib.escapeShellArg (dirOf targetPath)}
          run ln -sfn ${lib.escapeShellArg "${outOfStoreBasePath}/${relPath}"} ${lib.escapeShellArg targetPath}
        ''
      ) ghosttyDirectLinks
    )
  );

  # 이미 맞는 링크면 그대로 두고, 실제 폴더는 충돌 없는 백업 이름으로 옮긴 뒤 링크한다.
  # 실제 폴더에 ln -sfn을 쓰면 폴더 안에 링크가 생기므로 쓰지 않는다.
  home.activation.linkRaycastScriptsDirect = lib.mkIf raycastScriptsDirectLink (
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      raycastScriptsSrc=${lib.escapeShellArg "${outOfStoreBasePath}/${raycastScriptsDir}"}
      raycastScriptsDst=${lib.escapeShellArg "${config.home.homeDirectory}/${raycastScriptsDir}"}
      if [ ! -d "$raycastScriptsSrc" ]; then
        errorEcho "Raycast scripts source is missing: $raycastScriptsSrc"
        exit 1
      elif [ -L "$raycastScriptsDst" ] && [ "$(readlink "$raycastScriptsDst")" = "$raycastScriptsSrc" ]; then
        verboseEcho "Raycast scripts link is up to date: $raycastScriptsDst"
      elif [ -L "$raycastScriptsDst" ]; then
        run ln -sfn "$raycastScriptsSrc" "$raycastScriptsDst"
      elif [ -d "$raycastScriptsDst" ]; then
        raycastScriptsBackup="$raycastScriptsDst.pre-nix-backup"
        if [ -e "$raycastScriptsBackup" ] || [ -L "$raycastScriptsBackup" ]; then
          raycastScriptsBackup="$raycastScriptsBackup-$(date +%Y%m%d-%H%M%S)"
        fi
        if [ -e "$raycastScriptsBackup" ] || [ -L "$raycastScriptsBackup" ]; then
          errorEcho "Raycast scripts backup path already exists: $raycastScriptsBackup"
          exit 1
        fi
        run mv "$raycastScriptsDst" "$raycastScriptsBackup"
        run ln -s "$raycastScriptsSrc" "$raycastScriptsDst"
      elif [ -e "$raycastScriptsDst" ]; then
        errorEcho "Unexpected non-directory at $raycastScriptsDst; move it away and switch again."
        exit 1
      else
        run mkdir -p "$(dirname "$raycastScriptsDst")"
        run ln -s "$raycastScriptsSrc" "$raycastScriptsDst"
      fi
    ''
  );
}

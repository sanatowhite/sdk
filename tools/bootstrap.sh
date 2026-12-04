#!/usr/bin/env bash
#
# Fork this repo, then run from the repo root (this script lives in tools/):
#   ./tools/bootstrap.sh com.yourcompany.yourapp "Your App Name"
#
# ⚠️ 布局换了（功能模块优先）：Gradle 的根就是仓库根，Android 模块的身体在
#    <module>/android/。所以 REPO_ROOT = 仓库根 = Gradle 根，version.properties /
#    settings.gradle.kts / logkit/android/ 全都在这一层，**不再**有 ../xxx 前缀——
#    这个脚本里每一处 `../` 都是旧布局的残留，改回去就是 bug。
#
# This renames the template's io.sanato.apptemplate namespace to your own
# applicationId everywhere it appears (package declarations, imports,
# namespace/applicationId in Gradle, AndroidManifest, JVM descriptors inside
# baseline profiles, proguard rules) and updates the app's display name.
#
# :updatechecker (io.sanato.updatechecker), every published SDK module
# (io.sanato.appkit.* — see PUBLISHED_MODULES below for the full current list,
# it must stay in sync with the root build.gradle.kts sdkModules list), and
# :logkit (io.sanato.logkit, not published yet but frozen the same way — see
# UNPUBLISHED_PROTECTED_MODULES below) are never touched — see the
# "three-segment token" note in Step 2 below for why that's true by
# construction, not just by carefully-written exclude globs.
set -euo pipefail

# ── Step 0: preflight ─────────────────────────────────────────────
if [ $# -lt 1 ]; then
  echo "Usage: $0 <new.application.id> [\"App Display Name\"]" >&2
  exit 1
fi

NEW_APP_ID="$1"
NEW_APP_NAME="${2:-}"
readonly TEMPLATE_APP_ID="io.sanato.apptemplate"
readonly TEMPLATE_APP_ID_SLASH="io/sanato/apptemplate"

# Every module published as an external Maven coordinate — none of these carry
# io.sanato.apptemplate at all (they live under io.sanato.appkit.*, structurally
# divergent at the third path segment, same trick as updatechecker), but they
# each get an explicit --exclude-dir / assertion below anyway: defense in depth,
# not reliance on "the string just happens not to be there". Extend this list
# whenever a new published module is added — it must match the root
# build.gradle.kts `sdkModules` list (minus the leading `:`), or verifyModuleGraph's
# smoke-test step at the end of this script would be the only thing to catch the
# drift, and only if the missing module happens to break something.
readonly PUBLISHED_MODULES="updatechecker backupkit backupkit-drive core-common core-common-hilt core-init core-init-hilt core-ui core-net core-data core-data-hilt core-telemetry core-telemetry-hilt net-telemetry-hilt core-auth core-files core-flags core-i18n permissionkit integritykit auth-firebase auth-net-hilt debug-tools telemetry-firebase feature-settings feature-feedback feature-licenses feature-update feature-auth feature-im downloadkit downloadkit-hilt safemodekit core-im-crypto core-im im-transport-slack im-transport-feishu im-transport-firebase im-hilt sdk-bom"

# :logkit isn't in sdkModules — it isn't published yet (see CLAUDE.md's
# ":logkit 五条铁律" #1, gated out of the JITPACK path). Kept as a separate
# list rather than folded into PUBLISHED_MODULES so that list stays a clean
# mirror of root build.gradle.kts's sdkModules (checked nowhere else but that
# comment above — don't let this list drift from it either).
readonly UNPUBLISHED_PROTECTED_MODULES="logkit"
readonly ALL_PROTECTED_MODULES="$PUBLISHED_MODULES $UNPUBLISHED_PROTECTED_MODULES"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# 幂等守卫:找不到模板 token 就判定已经跑过一次了,不重复执行(也不报错,
# 方便 CI/脚本重复调用时不用自己判断)。
#
# ⚠️ 这里刻意只按 `--exclude-dir=build/.git/.build` 找 token，不套后面那两个
# prune 数组：那两张表（ALL_PROTECTED_MODULES）要到 Step 1 才构造，而这一步是
# 它的前置守卫。历史上这里引用的是一个早已被删掉的 ${STANDALONE_DIR_EXCLUDES[@]}，
# 在 `set -u` 下就是 "unbound variable" —— 也就是说这个脚本从那次改名起就跑不起来，
# 直到功能模块优先改造把它在隔离 clone 里真跑了一次才暴露出来。别再往这里塞数组。
if ! grep -rq "$TEMPLATE_APP_ID" --include="*.kt" --include="*.kts" --include="*.xml" \
      --exclude-dir=build --exclude-dir=.build --exclude-dir=.git . 2>/dev/null; then
  echo "No '$TEMPLATE_APP_ID' token found — this repo looks like it has already been bootstrapped. Nothing to do."
  exit 0
fi

if [ -n "$(git status --porcelain)" ]; then
  echo "::error:: Working tree is not clean. Commit or stash your changes before running bootstrap.sh." >&2
  git status --short >&2
  exit 1
fi

# applicationId 校验:格式 + 每一段都不能是 Java/Kotlin 关键字(比如
# com.acme.new.app 会让 Kotlin 编译器直接崩,报错完全指不到根因,这里提前挡住)。
if ! [[ "$NEW_APP_ID" =~ ^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$ ]]; then
  echo "::error:: '$NEW_APP_ID' is not a valid applicationId (expected lowercase, dot-separated, e.g. com.acme.myapp)." >&2
  exit 1
fi
if [[ "$NEW_APP_ID" == android.* || "$NEW_APP_ID" == com.google.* ]]; then
  echo "::error:: applicationId must not start with 'android.' or 'com.google.' (reserved namespaces)." >&2
  exit 1
fi
readonly KOTLIN_KEYWORDS="as break class continue do else false for fun if in interface is null object package return super this throw true try typealias typeof val var when while"
IFS='.' read -ra SEGMENTS <<<"$NEW_APP_ID"
for segment in "${SEGMENTS[@]}"; do
  for keyword in $KOTLIN_KEYWORDS; do
    if [ "$segment" = "$keyword" ]; then
      echo "::error:: applicationId segment '$segment' is a Kotlin keyword and cannot be used as a package name." >&2
      exit 1
    fi
  done
done

# ⚠️ 替换串必须是 `/`，不能写成 `\/`：bash 的 ${var//pat/rep} 里反斜杠**不是转义符**，
# `\/` 会逐字产生 `反斜杠 + /`，于是 `com.acme.app` 变成 `com\/acme\/app` —— 目录名里
# 真的带反斜杠（git status 会把它显示成 "com\\/acme\\/demoapp"）。这个 bug 从改名那天
# 起就在，只有在隔离 clone 里跑完整个 bootstrap 才看得出来。
NEW_APP_ID_SLASH="${NEW_APP_ID//.//}"
BRANCH_NAME="bootstrap/${NEW_APP_ID##*.}"
git switch -c "$BRANCH_NAME"
echo "==> Working on branch $BRANCH_NAME (abort any time with: git switch main && git branch -D $BRANCH_NAME)"

# ⚠️ `git switch main` alone does NOT discard staged changes (git mv stages
# renames immediately) — they carry over onto main's working tree uncommitted.
# A real rollback needs a hard reset on the branch being abandoned *before*
# switching away from it.
rollback() {
  echo "::error:: $1 Rolling back." >&2
  git reset --hard HEAD >/dev/null
  git clean -fd >/dev/null
  git switch main --quiet
  git branch -D "$BRANCH_NAME" >/dev/null
  exit 1
}

# ── Step 1: move source directories ──────────────────────────────
# 覆盖所有 source root:main/test/androidTest/debug/release/staging/testFixtures。
# 每个 ALL_PROTECTED_MODULES 里的目录整个不参与遍历——glob 里从不出现它们的路径。
echo "==> Moving source directories to the new package path"
OLD_PATH_SUFFIX="io/sanato/apptemplate"
NEW_PATH_SUFFIX="$NEW_APP_ID_SLASH"

FIND_PRUNE_ARGS=(-not -path "*/build/*" -not -path "./.git/*" -not -path "./.build/*" -not -path "./tools/*")
for m in $ALL_PROTECTED_MODULES; do
  FIND_PRUNE_ARGS+=(-not -path "./$m/*")
done

find . -type d -path "*/$OLD_PATH_SUFFIX" \
  "${FIND_PRUNE_ARGS[@]}" \
  | while read -r old_dir; do
    new_dir="${old_dir%$OLD_PATH_SUFFIX}$NEW_PATH_SUFFIX"
    mkdir -p "$(dirname "$new_dir")"
    if [ "$old_dir" != "$new_dir" ]; then
      # macOS 文件系统大小写不敏感——如果新旧路径只差大小写,git mv 直接同名会
      # 静默失败,必须先挪到一个临时名字再挪回目标名字。
      if [ "$(echo "$old_dir" | tr '[:upper:]' '[:lower:]')" = "$(echo "$new_dir" | tr '[:upper:]' '[:lower:]')" ]; then
        tmp_dir="${old_dir}.bootstrap-tmp-$$"
        git mv "$old_dir" "$tmp_dir"
        git mv "$tmp_dir" "$new_dir"
      else
        git mv "$old_dir" "$new_dir"
      fi
    fi
  done

# 搬完之后清空祖先目录——只在 */java、*/kotlin 子树下做,避免误删合法的空 res 目录。
find . \( -path "*/java/io/sanato" -o -path "*/kotlin/io/sanato" \) -type d -empty \
  "${FIND_PRUNE_ARGS[@]}" -delete 2>/dev/null || true

# ── Step 2: text replacement ──────────────────────────────────────
# 三种形态缺一不可:
#   点分   io.sanato.apptemplate      → package/import/namespace/applicationId/md
#   斜杠分 io/sanato/apptemplate      → 最容易漏:baseline-prof.txt 里是 JVM 描述符
#                                       Lio/sanato/apptemplate/MainActivity;,
#                                       CI 路径,kover includes
# 用 perl -0777 -pi 而不是 sed -i——macOS 要 sed -i ''、GNU 不接受,跨平台脚本
# 必踩的坑,perl 两边行为一致。
#
# ⚠️ 替换 token 绝不能是两段的 io.sanato——三段 token 与 io.sanato.updatechecker/
# io.sanato.logkit 在第三段(apptemplate vs updatechecker/logkit)就分叉,即使
# 下面的路径排除失效,也不会误伤这两个模块的任何一行。这是设计层面的双保险,
# 不是靠脚本小心。
echo "==> Rewriting $TEMPLATE_APP_ID references to $NEW_APP_ID"
# ⚠️ 用 # 做 perl s/// 的分隔符,不用默认的 /——两个 token 本身都含 /(斜杠分形态),
# 用 / 当分隔符会被内容里的 / 提前截断,报 "Backslash found where operator expected"。
#
# ⚠️ build-logic/**【不】排除:SanatoAndroidApplicationConventionPlugin.kt 里
# `applicationId = "io.sanato.apptemplate"` 这一行的注释自己写着"bootstrap.sh
# 唯一的替换点"——之前这里排除了整个 build-logic/,导致这一行永远替换不到,
# 每个 fork 跑完 bootstrap.sh 后 `:app` 的 applicationId 仍然是
# io.sanato.apptemplate,google-services 插件会直接报"找不到匹配的 client"
# 硬失败(在隔离 clone 里跑通整个流程时抓到的真实 bug,不是假设)。
# build-logic 下再无第二处 io.sanato.apptemplate 引用(已核实),排除它整体没有
# 保护到任何东西,只是把这一行漏掉了。
TEXT_PRUNE_ARGS=(-not -path "./.git/*" -not -path "*/build/*" -not -path "./.build/*" -not -path "./tools/*")
for m in $ALL_PROTECTED_MODULES; do
  TEXT_PRUNE_ARGS+=(-not -path "./$m/*")
done

find . -type f \( -name "*.kt" -o -name "*.kts" -o -name "*.xml" -o -name "*.pro" \
  -o -name "*.md" -o -name "*.txt" -o -name "*.toml" -o -name "*.properties" -o -name "*.json" \) \
  "${TEXT_PRUNE_ARGS[@]}" \
  -print0 | xargs -0 perl -0777 -pi \
    -e "s#\Q$TEMPLATE_APP_ID_SLASH\E#$NEW_APP_ID_SLASH#g;" \
    -e "s#\Q$TEMPLATE_APP_ID\E#$NEW_APP_ID#g;"

# ── Step 3: immediate assertions (abort + rollback on failure) ────
echo "==> Verifying protected modules were not touched"
for m in $ALL_PROTECTED_MODULES; do
  if [ -n "$(git status --porcelain -- "$m")" ]; then
    rollback "bootstrap.sh modified files under $m/ — protected modules must never be rewritten."
  fi
done

# ── Step 3b: 签名材料与 logkit 收件方密钥（只告警，不阻断）──────────
# 这两件事 bootstrap 做不了（一个要你的 keystore，一个要当场生成密钥对），
# 但它们漏做的后果都一样：fork 带着模板的私有资产上线。所以至少在这里
# 把它们变成退出前必须看见的两行，而不是只躺在 TEMPLATE.md 的第 8 步里。
echo "==> Checking signing material is not going to be committed"
# 本仓库故意提交了一份 DEMO 签名身份（见 app/android/signing/README.md），
# `keystore.properties` 也因此被 .gitignore 反向豁免。fork 必须把它删掉：
# 否则你的 app 和本模板的 demo app 共用签名身份，任何拿到模板仓库的人都能签出一个
# 能覆盖安装你 APK 的包。
DEMO_SIGNING_FILES="keystore.properties app/android/signing/demo-release.keystore app/android/signing/README.md"
if [ -e keystore.properties ] || [ -e app/android/signing/demo-release.keystore ]; then
  echo "==> Removing the template's DEMO signing identity (a fork must not inherit it)"
  git rm -q --ignore-unmatch $DEMO_SIGNING_FILES || true
  rmdir app/android/signing 2>/dev/null || true
  echo "    removed. Generate your own before publishing:"
  echo "      keytool -genkeypair -keystore ~/your-release.keystore -alias upload -keyalg RSA -keysize 4096 -validity 10000"
  echo "    then write keystore.properties (store.file store.password key.alias key.password),"
  echo "    or set the four RELEASE_* / STORE_* / KEY_* secrets for CI."
fi
# 模板自己发 demo 包时会传 -PallowTemplateRecipientKey 豁免"必须换掉 logkit 收件方密钥"
# 这道闸。fork 不能继承这个豁免，否则闸形同虚设 —— 所以在这里把它从 workflow 里摘掉。
if grep -q "allowTemplateRecipientKey" .github/workflows/release.yml 2>/dev/null; then
  echo "==> Removing the template-only -PallowTemplateRecipientKey exemption from release.yml"
  perl -ni -e 'print unless /-PallowTemplateRecipientKey|allowTemplateRecipientKey.*豁免|demo app is \*the\* template/' .github/workflows/release.yml
  echo "    现在 release 会因 :app:verifyRecipientKeyRotation 失败，直到你跑 tools/logkit-keygen.sh"
  echo "    并把新公钥贴进 logkit/android/src/main/java/io/sanato/logkit/BuiltInRecipientKey.kt。"
fi

for f in release.keystore; do
  if ! git check-ignore -q "$f"; then
    echo "⚠️  $f 未被 .gitignore 忽略——本仓库本该忽略它。请检查 .gitignore 是否被改动。"
  fi
done

echo "==> Checking the :logkit recipient key was rotated"
if [ -f logkit/android/keys/debug-private-key.pem ]; then
  echo ""
  echo "⚠️  :logkit 仍在用模板的 THROWAWAY 收件方密钥。"
  echo "    那把私钥就在 logkit/android/keys/debug-private-key.pem（本仓库公开可读），"
  echo "    也就是说你用户的所有日志，任何人拿到本仓库都能解。"
  echo "    发版前必须做："
  echo "      1) tools/logkit-keygen.sh --out-dir ~/.logkit-keys"
  echo "      2) 把输出的公钥贴进 logkit/android/src/main/java/io/sanato/logkit/BuiltInRecipientKey.kt"
  echo "      3) 删除 logkit/android/keys/debug-private-key.pem"
  echo "    没做的话，release 流水线会在 :app:verifyRecipientKeyRotation 上直接失败"
  echo "    （-PrequireRecipientKeyRotation），本地 assembleRelease 不受影响。"
  echo ""
fi

echo "==> Verifying :updatechecker and :logkit still reference their own package"
for entry in "updatechecker:io.sanato.updatechecker" "logkit:io.sanato.logkit"; do
  dir="${entry%%:*}"
  own_id="${entry#*:}"
  if ! grep -rq "$own_id" --include="*.kt" "$dir/" 2>/dev/null; then
    rollback "$dir/ no longer references $own_id — something went badly wrong."
  fi
done

GREP_EXCLUDE_ARGS=(--exclude-dir=build --exclude-dir=.git --exclude-dir=.build --exclude-dir=build-logic --exclude-dir=tools)
for m in $ALL_PROTECTED_MODULES; do
  GREP_EXCLUDE_ARGS+=(--exclude-dir="$m")
done

# `|| true` on the whole assignment: grep legitimately returns exit 1 when it finds
# zero matches, which is the PASSING case here — under `pipefail` that would
# otherwise trip `set -e` and abort the script on the success path.
REMAINING_TEMPLATE_REFS=$(grep -rl "$TEMPLATE_APP_ID" --include="*.kt" --include="*.kts" \
  --include="*.xml" --include="*.md" --include="*.json" "${GREP_EXCLUDE_ARGS[@]}" . 2>/dev/null | wc -l | tr -d ' ') || true
if [ "$REMAINING_TEMPLATE_REFS" != "0" ]; then
  grep -rl "$TEMPLATE_APP_ID" --include="*.kt" --include="*.kts" --include="*.xml" --include="*.md" --include="*.json" \
    "${GREP_EXCLUDE_ARGS[@]}" . 2>/dev/null >&2
  rollback "$REMAINING_TEMPLATE_REFS file(s) still reference $TEMPLATE_APP_ID after replacement."
fi

# ── Step 4: project identity ──────────────────────────────────────
echo "==> Updating rootProject.name and version.properties"
perl -0777 -pi -e "s/^rootProject\.name\s*=.*$/rootProject.name = \"${NEW_APP_ID##*.}\"/m" settings.gradle.kts

if [ -n "$NEW_APP_NAME" ]; then
  echo "==> Setting app_name to \"$NEW_APP_NAME\" in every values-* directory"
  find app/android/src/main/res -type d -name "values*" | while read -r values_dir; do
    strings_file="$values_dir/strings.xml"
    if [ -f "$strings_file" ]; then
      perl -0777 -pi -e "s/(<string name=\"app_name\">).*?(<\/string>)/\${1}$NEW_APP_NAME\${2}/" "$strings_file"
    fi
  done
fi

# ⚠️ 只替换这两行,不能整份覆盖——这个文件同时还带着 sdkGroup=/sdkVersion=
# 两个 key(SDK 模块发布坐标用,和这里的 app versionCode/versionName 是两条独立
# 的轴,见 ADR 0005/0008)。早期版本用 `cat > ... <<EOF` 整份覆盖过这个文件,
# 会把 sdkGroup/sdkVersion 一起删掉,导致任何 apply 了
# sanato.android.library.published 的模块在配置期直接崩——这个脚本自己的
# smoke test 步骤会当场抓到,但抓到时已经晚了,不如从根上不产生这个 bug。
perl -pi -e 's/^versionCode=.*$/versionCode=1/; s/^versionName=.*$/versionName=0.1.0/' version.properties

# ── Step 5: launcher icon (honest limitation, not a silent no-op) ─
echo ""
echo "⚠️  bootstrap.sh does not generate a real launcher icon (no ImageMagick/binary"
echo "    image processing dependency by design). app/android/src/main/res/drawable/ic_launcher_*.xml"
echo "    are still the template's placeholder vector shapes."
echo "    Open Android Studio > right-click app/android/ > New > Image Asset to replace them."
echo ""

# ── Step 6: render the fork's own README from the template ───────
if [ -f docs/templates/README.app.md ]; then
  echo "==> Rendering README.md for the forked app"
  perl -pi -e "s/\{\{APP_NAME\}\}/${NEW_APP_NAME:-$NEW_APP_ID}/g; s/\{\{APP_ID\}\}/$NEW_APP_ID/g" \
    docs/templates/README.app.md > README.md
fi

# ── Step 7: self-destruct + smoke test ────────────────────────────
echo "==> Removing bootstrap.sh (single-use) and staging all changes"
git add -A
# 单点自毁：脚本现在只在 tools/bootstrap.sh 一处（旧的 android/scripts/ 与根
# scripts/ 转发壳两条路径已经随着布局改造合并掉了）。删完再 `git add -A` 就够——
# 之前这里还有一行手写的 `git rm --cached ... :(top)tools/bootstrap.sh`，未加引号的
# `:(top)` 在 bash 里是语法错误（`(` 起子 shell），于是脚本每次都在这一行
# "syntax error near unexpected token `('" 退出，而它已经把自己删掉了——在隔离
# clone 里真跑一次才暴露出来。别再手写 pathspec magic，`git add -A` 会处理删除。
rm -f tools/bootstrap.sh
git add -A

echo "==> Smoke test: assembling debug + running :updatechecker/:logkit tests + verifying module/publish-set graphs"
if ./gradlew :app:assembleDebug :updatechecker:test :logkit:test verifyModuleGraph verifySdkModuleList verifySdkBomConstraints --stacktrace; then
  git commit -m "Bootstrap: rename $TEMPLATE_APP_ID -> $NEW_APP_ID"
  echo ""
  echo "✅ Bootstrap complete on branch $BRANCH_NAME. Review the diff, then merge to main:"
  echo "     git diff main..$BRANCH_NAME --stat"
  echo "     git switch main && git merge $BRANCH_NAME"
else
  echo ""
  echo "::error:: Smoke test failed — changes were NOT committed, left uncommitted on branch $BRANCH_NAME for you to inspect." >&2
  exit 1
fi

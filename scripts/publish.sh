#!/bin/bash
#===============================================
# yy_rustdesk_build_public - 统一发布脚本（唯一入口）
#
# 一次发布 = 一个发布提交 + 一个版本 tag + 一次 push：
#   1. 读 VERSION，patch +1
#   2. 写回 VERSION，commit "release: vX"
#   3. 打 tag vX（指向该提交）
#   4. git push origin main vX  ← 只推一次
#
# 为什么触发源是 main 而不是 tag：
#   GitHub 缓存规则明确写着「不同 tag 名之间互不可见」，只有当前分支 / 默认分支
#   可见。要「每版独立 tag」「构建中推代码不受影响」「缓存长期命中」同时成立，
#   触发 ref 只能是 main。tag 在这里只作版本标记与 Release 名。
#
# 构建期间的代码推送不受影响：workflow 在触发瞬间锁定 github.sha，
# 源码只在 bump-version 里 clone 一次并打成 artifact 快照。
#
# 全程只用完整 refspec，不用 "main" 这种短名：
#   仓库里若存在同名 tag（历史上确实有过 refs/tags/main），短名在 git 2.51 下
#   会被判为歧义 —— rev-parse --abbrev-ref HEAD 返回 "heads/main"，
#   git push origin main 直接报 "src refspec main matches more than one"。
#   脚本用 refs/heads/main:refs/heads/main 就与这些野 ref 无关。
#
# 用法：
#   bash scripts/publish.sh           # 正常发版（VERSION +1）
#   bash scripts/publish.sh --dry-run # 只打印将做什么
#===============================================
set -euo pipefail
cd "$(dirname "$0")/.."

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

REMOTE="${REMOTE:-origin}"
BRANCH="main"
BRANCH_REF="refs/heads/$BRANCH"
TRACKING_REF="refs/remotes/$REMOTE/$BRANCH"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -f VERSION ] || die "缺 VERSION 文件（初值应为当前 app_version）"

CUR=$(tr -d ' \n' < VERSION)
case "$CUR" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) die "VERSION 内容不是 X.Y.Z：'$CUR'" ;;
esac
IFS='.' read -r MAJOR MINOR PATCH <<< "$CUR"
NEW="${MAJOR}.${MINOR}.$((PATCH + 1))"
TAG="v$NEW"

echo "当前版本: $CUR  →  本次发布: $NEW  (tag: $TAG)"

# ── 预检 1：必须在 main 上 ──
# 必须比完整 ref：仓库若有 refs/tags/main，symbolic-ref --short 和
# rev-parse --abbrev-ref 都会返回 "heads/main"（git 为消歧加长），短名比较必挂。
HEAD_FULL=$(git symbolic-ref -q HEAD || true)
[ -n "$HEAD_FULL" ] || die "当前是 detached HEAD，请先 git checkout $BRANCH"
[ "$HEAD_FULL" = "$BRANCH_REF" ] || die "当前在 ${HEAD_FULL#refs/heads/}，请先切到 $BRANCH"

# ── 预检 2：工作区必须干净，否则 release 提交会把杂项一起带进去 ──
if [ -n "$(git status --porcelain)" ]; then
  echo "ERROR: 工作区有未提交改动，先处理掉再发版：" >&2
  git status --short >&2
  exit 1
fi

# ── 预检 3：同名野 tag 提醒（不影响本脚本，但会让手敲的 git push origin main 失败） ──
if git rev-parse --verify -q "refs/tags/$BRANCH" >/dev/null; then
  echo "注意：仓库里存在 refs/tags/$BRANCH（野 tag），脚本用完整 refspec 不受影响，"
  echo "      但你手敲 'git push $REMOTE $BRANCH' 会报 src refspec 匹配多处。清理："
  echo "        git tag -d $BRANCH && git push $REMOTE :refs/tags/$BRANCH"
  echo ""
fi

if [ "$DRY_RUN" = "1" ]; then
  echo "[dry-run] 会执行：写 VERSION → commit 'release: $TAG' → tag $TAG → push $BRANCH_REF $TAG"
  exit 0
fi

# ── 同步远端（只抓分支，不抓 tag；-- 显式 refspec 避开同名 tag 歧义） ──
git fetch "$REMOTE" "$BRANCH_REF:$TRACKING_REF"
git merge --ff-only "$TRACKING_REF" >/dev/null || die "本地 $BRANCH 与远端分叉，请先手动 rebase/push 处理"

# ── 同名 tag 已存在有两种情况：已发布（拒绝重发）、上次构建失败（删掉重打） ──
if git rev-parse --verify -q "refs/tags/$TAG" >/dev/null; then
  if gh release view "$TAG" >/dev/null 2>&1; then
    die "$TAG 已发布，不能重复发同一版本。请先把 VERSION 调高再发。"
  fi
  echo "$TAG 已存在但未发布（上次构建失败），删除本地与远端旧 tag 后重打"
  git tag -d "$TAG" >/dev/null 2>&1 || true
  git push "$REMOTE" ":refs/tags/$TAG" >/dev/null 2>&1 || true
fi

# ── 提交 + 打 tag ──
echo "$NEW" > VERSION
git add VERSION
git commit -m "release: $TAG" >/dev/null
git tag "$TAG"

# ── 一次 push：分支的更新触发 workflow，tag 只作标记（workflow 不监听 tag） ──
if ! git push "$REMOTE" "$BRANCH_REF:$BRANCH_REF" "refs/tags/$TAG"; then
  echo "" >&2
  echo "ERROR: 推送失败。本地已生成 release 提交与 $TAG，但远端没更新。" >&2
  echo "       排查后可重跑同一版本：git push $REMOTE $BRANCH_REF:$BRANCH_REF refs/tags/$TAG" >&2
  exit 1
fi

echo ""
echo "已推送：$(git rev-parse --short HEAD)  $TAG"
echo "已触发统一构建（APK + light + control），版本 $NEW"
echo "运行状态: https://github.com/readgo/yy_rustdesk_build_public/actions"
echo "产物地址: https://github.com/readgo/yy_rustdesk_build_public/releases/tag/$TAG"
echo ""
echo "构建失败但 Release 未生成时，用空提交重跑同一版本："
echo "  git commit --allow-empty -m 'retry: $TAG' && git push $REMOTE $BRANCH_REF:$BRANCH_REF"

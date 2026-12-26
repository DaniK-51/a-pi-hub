# RELEASING — как выпустить релиз a-pi-hub

Релиз = git-тег `vMAJOR.MINOR.PATCH` + GitHub Release (создаётся автоматически
workflow'ом `.github/workflows/release.yml`). Проект — не npm-пакет; установка у
пользователей — `git clone --recurse-submodules` + `./install.sh`.

## Чек-лист релиза

1. **Обновить версию в коде**: `SERVER_INFO = { …, version: "X.Y.Z" }` в `mcp.mjs`.
   Это единственное место с версией в коде; release-workflow **упадёт**, если тег
   и `SERVER_INFO.version` не совпадают (защита от забытого бампа).
2. **Обновить `CHANGELOG.md`** (Keep a Changelog) — когда он заведён (см. CI-CD-PLAN.md).
3. **Закоммитить и слить в `main`** (PR → зелёный CI → merge).
4. **Тег и пуш**:
   ```bash
   git checkout main && git pull
   git tag -a vX.Y.Z -m "vX.Y.Z"
   git push origin vX.Y.Z
   ```
   Prerelease-теги `vX.Y.Z-rc.N` допустимы: сверка идёт по базе `X.Y.Z`,
   публикация помечается как prerelease.
5. **Проверить Actions**: `release` workflow прогнёт `ci` (lint + test + install-smoke),
   сверит тег с `SERVER_INFO.version` и создаст GitHub Release
   (`gh release create --generate-notes`). Notes дополнить вручную при необходимости.

## Dry-run без публикации

Actions → `release` → Run workflow (`workflow_dispatch`, ветка с workflow'ом),
ввести `simulate_tag` (например `v0.1.0`) — прогонится тот же путь сверки версии
без создания релиза. Полезно перед первым реальным тегом.

## Что попадает в релиз

- GitHub Release с авто-notes (по conventional-коммитам) и стандартными
  source-tarballs GitHub.
- **Важно**: source-tarballs GitHub **не содержат submodule `a-pi`**. Notes релиза
  это повторяют; честный путь установки — `git clone --recurse-submodules`.
- Артефакты (tar.gz с файлами менеджера) — не прикладываются (опциональное
  расширение, см. CI-CD-PLAN.md).

## Откат

```bash
gh release delete vX.Y.Z --yes
git push origin :refs/tags/vX.Y.Z
git tag -d vX.Y.Z
```

## SemVer (кратко)

- 0.x: ломающие изменения допустимы в minor (фиксируя в changelog/notes).
- Ломка протокола `/spoke` или контракта entry (`{type,role,id,preview,text}`) — major.
- С 1.0.0 — строгий SemVer по REST и протоколу `/spoke`.

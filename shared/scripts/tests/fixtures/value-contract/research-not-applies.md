---
type: Research
title: 一覧の並び順を調べる
description: 一覧の並び順の既定がどこで決まるかを調べた
status: stable
---
# 調査結果

## 基準
- 基準コミット: app abc1234
- 取得日時: 2026-01-10 10:00 +0900

## 前提の判定
- [正しい] 並び順は API の既定で決まる（src/list/list.query.ts:L40）

## 値の意味の契約
判定: 当たらない（読むだけの調査で、値を書く入口も保存の形も変えない）

## 質問 1: 並び順の既定

### 回答
[Read] 作成日時の降順（src/list/list.query.ts:L40）。

## 未確認事項
- なし

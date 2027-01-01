# MuMuPad — iPad 綜合體

SwiftUI，iPad 優先（側邊欄＋儀表板）、iPhone 相容。

## 功能
1. **總覽儀表板**：大小事數據、班群通知、免費遊戲、考試、課表一頁看完
2. **大小事數據**：IG/Threads 觀看粉絲（本機範例＋手動更新，架構預留 API）
3. **班群通知**：統整格式顯示（範例資料，預留 LINE 統整串接）
4. **免費遊戲**：Epic 倒數＋截止前一天本地提醒
5. **課表與考試**：平日 07:10–17:30、週三至 13:00；考試倒數
6. **讀書計時**：番茄鐘（5–90 分鐘）
7. **車牌辨識**：相機預覽＋介面架構，**模型尚未串接**（需 YOLOv9+CCT 轉 CoreML）

## 怎麼拿到 IPA（不用 Mac）
1. 在 GitHub 建一個 repo（private 也可以），把這個資料夾全部推上去：
   ```bash
   git init && git add . && git commit -m "MuMuPad"
   git remote add origin https://github.com/你的帳號/mumupad.git
   git push -u origin main
   ```
2. GitHub repo → **Actions** 分頁 → 「Build unsigned IPA」會自動跑（或按 Run workflow）。
3. 跑完點進該次執行 → 下方 **Artifacts** 下載 `MuMuPad-unsigned-ipa`，解壓得到 `MuMuPad-unsigned.ipa`。

## 簽名安裝（免費，7 天重簽）
未簽名 IPA 不能直接裝，要用自己的 Apple ID 簽：
- **AltStore** 或 **SideStore**：電腦裝 AltServer（SideStore 可免電腦），iPad 連上後把 IPA 簽名安裝。
- 免費 Apple ID 簽的 App **7 天到期**，到期前用 AltStore/SideStore 重新整理（refresh）即可，不用重裝、資料還在。
- 免費帳號同時最多簽 3 個 App。
- 要永久免重簽：Apple Developer Program US$99/年，或上架 App Store。

## 本機開發（有 Mac 時）
```bash
brew install xcodegen
xcodegen generate
open MuMuPad.xcodeproj
```

## 限制（誠實版）
- 數據/通知目前是本機範例＋手動更新，未接即時 API（架構在 `Services/DataService.swift` 預留）。
- 車牌辨識只有相機預覽，模型未串接，不會讀號碼。
- 本專案在 Linux VM 撰寫，未實際編譯驗證；第一次 Actions 若報錯，把 log 貼回來修。
- App 圖示是佔位（Assets.xcassets 無圖檔），裝起來是空白圖示，可自行放 1024 圖。

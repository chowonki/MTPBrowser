# MTP 브라우저 (MTP Browser)

Android 휴대폰·카메라(MTP/PTP)의 파일을 **macOS 최신 Finder처럼** 탐색하는 네이티브 SwiftUI 앱입니다.
macOS 27 Finder와 같은 생김새(떠 있는 사이드바, 유리 캡슐 툴바, 동그란 검색 버튼)이며 macOS 26 이상에서 실행됩니다.

## 기능

- 사이드바: 연결된 기기 › 저장소(내장 메모리·SD 카드, 사용량 막대), 꺼내기 버튼, 즐겨찾기 폴더
- 보기 3가지: **아이콘**(사진·동영상 썸네일, 크기 슬라이더) / **목록**(이름·수정일·크기·종류 정렬) / **계층**(컬럼 + 미리보기)
- 뒤로·앞으로·상위 폴더, 경로 막대, 상태 막대(항목 수·사용 가능 공간), 현재 폴더 검색
- Finder ↔ 기기 **드래그 앤 드롭**(올리기·내려받기), 기기 안에서 폴더로 끌어 이동
- 폴더 통째로 올리기/내려받기, 이름 충돌 시 대치·둘 다 유지·건너뛰기
- 새 폴더, 이름 변경, 삭제, 정보 가져오기, 훑어보기(스페이스), 더블클릭으로 Mac 앱에서 열기
- 전송 목록(진행률·속도·취소·Finder에서 보기)
- macOS 카메라 데몬(`ptpcamerad`)이 기기를 잡고 있으면 자동으로 종료하고 연결
- 단축키: ⌘[ ⌘] ⌘↑ ⌘↓, ⌘1/2/3, ⇧⌘N, ⌘⌫, ⌘I, ⌘R, ⇧⌘D(다운로드), ⌘U(올리기)

## 빌드

Xcode 16 이상(권장 Xcode 26)이 설치된 Mac에서:

```bash
./build-app.sh
```

`build/MTP Browser.app`, `build/MTPBrowser-1.0.0.zip`, `build/MTPBrowser-1.0.0.dmg`가 만들어집니다.
개발 중에는 `swift run` 으로 바로 실행할 수도 있습니다. Xcode에서 열려면 `Package.swift`를 여세요.

## 구조

| 경로 | 내용 |
|---|---|
| `Sources/CLibUSB` | libusb 1.0.27 (LGPL-2.1, 정적 포함 — Homebrew 불필요) |
| `Sources/MTPKit` | USB 전송, PTP/MTP 트랜잭션 엔진, 기기 API (async) |
| `Sources/MTPBrowser` | SwiftUI 앱 (모델 + Finder 스타일 화면) |
| `Support` | Info.plist, 앱 아이콘 원본 |

## 연결 안 될 때

1. 휴대폰 알림 → USB 사용 용도를 **파일 전송**으로
2. 휴대폰 잠금 해제 → ‘휴대전화 데이터 액세스 허용’ → **허용**
3. 사진·이미지 캡처·Android File Transfer·OpenMTP 앱 종료


## Windows 버전 (MTP 탐색기)

`Windows/` 폴더는 Windows 11 파일 탐색기 스타일의 MTP 탐색기입니다 (WinUI 3 + Windows 내장 MTP 드라이버(WPD), 별도 드라이버 설치 불필요).

- 빌드: .NET SDK 8 이상이 설치된 Windows에서 `Windows\build.cmd` 실행 → `Windows\publish\MTPBrowser.exe`
- 기능: 탐색 창·주소 표시줄·검색, 자세히/아이콘 보기(사진 썸네일), 정렬, 새 폴더·이름 바꾸기·삭제·속성,
  잘라내기/복사/붙여넣기(파일 탐색기와 서로 복사), 파일 탐색기와 끌어다 놓기, Windows 11 스타일 복사 진행 창

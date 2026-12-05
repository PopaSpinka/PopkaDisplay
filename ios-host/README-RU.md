# PopkaDisplay iOS Host для LiveContainer

Это отдельный iOS Host-модуль для существующего Android-приёмника. Он не меняет Android-код и не создаёт второе приложение-приёмник: dylib загружается в выбранное гостевое приложение LiveContainer.

## Что уже заложено в этой ветке

- Обнаружение Android-приёмника Bonjour: \`_popkatablet._udp\`.
- PopkaDisplay protocol v3: P-256, точные поля Hello/Mode, ECDH, HKDF-SHA-256, AES-256-GCM и счётчики/окно от повторов.
- Сопряжение по 6-значному коду, который отображается на Android-планшете и вводится в гостевом приложении iPhone.
- Захват кадров ReplayKit и аппаратное HEVC-кодирование VideoToolbox в Annex B.
- Разбиение видео на фрагменты по 1200 байт, кэш последних 64 кадров, NACK-досылка и принудительный IDR после Recover.
- Приём существующих touch-пакетов Android и публикация события \`Notification.Name.popkaDisplayTouch\` для интеграционного адаптера.

## Что пока НЕ считается готовым

1. **Синтетическое касание UIKit не реализовано.** iOS не предоставляет публичного API для создания произвольных \`UITouch\` внутри другого приложения. Сейчас входящие события декодируются и публикуются как Notification; они не нажимают кнопки в гостевом приложении. Для полноценного управления нужен отдельный низкоуровневый input adapter, совместимый с конкретной версией iOS/LiveContainer и её правами. Не включайте случайные private-API хуки в основной поток без тестирования.
2. **LTR-режим кодера не портирован.** При Recover отправляется следующий IDR. Это безопаснее, но может давать более заметную паузу/битрейт, чем оригинальный Mac-кодер с подтверждёнными Long-Term References.
3. **ReplayKit и Bonjour надо проверить на устройстве.** Разрешения локальной сети принадлежат host-приложению LiveContainer; guest entitlements не превращают dylib в отдельное приложение. Если iOS не разрешит захват/локальную сеть в конкретной сборке LiveContainer, исходники это не обходят.
4. **Это исходный модуль, а не проверенный бинарник.** В этом окружении нет Xcode/iOS SDK и нельзя подтвердить компиляцию, подпись, инъекцию и работу на реальном iPhone/планшете. Для этого добавлен отдельный GitHub Actions build job.

## Сборка

На macOS с Xcode:

\`\`\`sh
cd ios-host
xcodebuild -scheme PopkaDisplayHost \\
  -sdk iphoneos \\
  -configuration Release \\
  -destination 'generic/platform=iOS' \\
  -derivedDataPath .build \\
  CODE_SIGNING_ALLOWED=NO
\`\`\`

Искомый продукт — \`libPopkaDisplayHost.dylib\` в каталоге Products сборки. GitHub Actions workflow \`.github/workflows/ios-host.yml\` собирает этот пакет без подписи и публикует dylib как artifact.

## Установка в LiveContainer

1. Дождитесь успешного CI artifact и скачайте dylib.
2. В LiveContainer откройте Tweaks, создайте отдельную папку для этого гостевого приложения, импортируйте dylib и назначьте эту папку в Settings → Tweak Folder.
3. Убедитесь, что для приложения не отключены TweakLoader и загрузка tweaks; перезапустите гостевое приложение.
4. Разрешите локальную сеть, когда iOS покажет запрос. Для Bonjour в host Info.plist нужны ключи из \`InfoPlist-Required-Keys.plist\`; если host-бандл LiveContainer уже не содержит эти ключи, dylib не может добавить их задним числом.
5. Откройте Android-приёмник на планшете в той же локальной сети. При первом сопряжении введите код с экрана планшета в диалог iPhone.

LiveContainer документирует app-specific tweak folders и загрузку dylib/framework; подпись tweak выполняется самим LiveContainer. Установка одного dylib не гарантирует, что ReplayKit/локальная сеть будут разрешены в каждом варианте host bundle.

## Протокол и совместимость

Код ориентирован на текущие \`docs/PROTOCOL.md\`, \`mac/engine/Protocol.swift\`, \`mac/engine/Crypto.swift\`, \`mac/engine/PiLink.swift\`, \`mac/engine/Encoder.swift\` и \`android/src/com/popka/display/Receiver.java\` в репозитории. Android-код не изменён.

Сначала нужно получить зелёную компиляцию CI, затем проверить pairing, первый IDR, стабильный видеопоток, NACK/Recover и перезапуск планшетного приёмника. После этого отдельно разрабатывать touch injection.

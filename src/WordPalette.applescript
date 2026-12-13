-- Called by WordPaletteCommands only. No UI scripting or Word automation.
-- Input and output contain a single raster, never the source Word document.
on editImage(encoded)
    set stage to ""
    set fd to missing value
    set answer to "ERROR: Не удалось открыть изображение. Документ не изменён."
    try
        set baseDir to (POSIX path of (path to home folder)) & "Library/Application Scripts/com.microsoft.Word/WordPalette/"
        set executablePath to baseDir & "WordPalette.app/Contents/MacOS/WordPalette"
        set stage to do shell script "/usr/bin/mktemp -d -t WordPalette"
        set src64 to stage & "/source.b64"
        set src to stage & "/source.bin"
        set png to stage & "/result.png"
        set fd to open for access POSIX file src64 with write permission
        write encoded to fd as «class utf8»
        close access fd
        set fd to missing value
        do shell script "/usr/bin/base64 -D -i " & quoted form of src64 & " -o " & quoted form of src
        with timeout of 3600 seconds
            set statusText to do shell script (quoted form of executablePath) & " " & quoted form of stage
        end timeout
        if statusText is "OK" then
            set encodedResult to do shell script "/usr/bin/base64 -i " & quoted form of png
            set answer to "OK:" & encodedResult
        else if statusText is "CANCEL" or statusText starts with "ERROR:" then
            set answer to statusText
        end if
    on error
        if fd is not missing value then
            try
                close access fd
            end try
        end if
        set answer to "ERROR: Не удалось запустить обработку. Проверьте установку редактора. Рисунок не изменён."
    end try
    -- Only a unique directory created by this invocation; never shared caches.
    if stage is not "" then
        try
            do shell script "/usr/bin/python3 -IB -c " & quoted form of "import os,sys,shutil; p=sys.argv[1]; assert os.path.basename(p).startswith('WordPalette.'); shutil.rmtree(p)" & " " & quoted form of stage
        end try
    end if
    return answer
end editImage

on messageFor(reason)
    if reason is "select" then return "Выделите один рисунок в документе и снова нажмите «Палитра»."
    if reason is "object" then return "Выберите встроенный PNG, JPEG или BMP в основном тексте. Для плавающего рисунка выберите «Обтекание текстом», затем «В тексте»."
    if reason is "protected" then return "Здесь нельзя безопасно заменить рисунок. Проверьте доступ на редактирование, защиту и режим исправлений."
    if reason is "changed" then return "Выделение изменилось. Ничего не применено. Выберите рисунок заново."
    if reason is "large" then return "Размер рисунка превышает 18 МиБ. Выберите файл меньшего размера."
    if reason is "write" then return "Word не смог заменить этот рисунок. Проверьте доступ на редактирование."
    return "Не удалось получить результат обработки. Рисунок не изменён."
end messageFor

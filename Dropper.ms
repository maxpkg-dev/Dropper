/*
    Dropper
    Drag archives, 3D files, and bitmap images into a compact 3ds Max toolbox.
    Package version comes from MaxPkg metadata; editable source runs never self-update.
*/

global dropperApp

struct DropperSettingsData (
    extractNextToArchive = true,
    customExtractFolder = "",
    customRarExecutable = "",
    showImporterDialogs = false,
    renameDuplicateNodes = true,
    renameDuplicateMaterials = true,
    createUniqueLayer = false,
    neverShowOrientationPanel = false,
    windowX = -1,
    windowY = -1
)

struct DropperSceneCandidateData (
    sourceFilePath,
    relativeFilePath,
    fileExtension,
    rendererTag = "other",
    versionLabel = "",
    isCompatible = true,
    warningMessage = "",
    errorMessage = ""
)

struct DropperRelinkResultData (
    availableCount = 0,
    relinkedCount = 0,
    ambiguousCount = 0,
    missingCount = 0,
    sharedCount = 0
)

struct DropperArchiveTaskData (
    sourceFilePath,
    targetFolderPath,
    depth = 0,
    isTopLevel = false,
    isSkippedByUser = false
)

struct DropperArchiveProviderData (
    providerType,
    executablePath,
    displayName
)

struct DropperProcessResultData (
    exitCode = -1,
    outputText = "",
    errorText = "",
    isCancelled = false
)

struct DropperArchiveProbeData (
    isProtected = false,
    isHeaderEncrypted = false,
    testEntryName = ""
)

-- One saved archive password. On disk the whole list is encrypted with Windows DPAPI for the current user.
struct DropperSavedPasswordData (
    passwordText = "",
    labelText = "",
    dateText = ""
)

-- state is #pending, #unlocked or #skipped.
struct DropperProtectedArchiveData (
    archiveFilePath = "",
    fileName = "",
    providerData = undefined,
    probeData = undefined,
    passwordText = undefined,
    state = #pending
)

-- Lives only for one drop. Passwords stay in memory and are cleared when the drop ends; they are never logged.
struct DropperPasswordSessionData (
    protectedArchives = #(),
    fittingPasswords = #(),
    skippedArchiveNames = #()
)

-- action is #try, #skip or #skipAll.
struct DropperPasswordPromptData (
    action = #skipAll,
    passwordText = undefined,
    selectedIndices = #()
)

struct DropperPlacementData (
    hasPlacedGroup = false,
    nextX = 0.0
)

-- Keep unfinished jobs alive across window closure/reload. Only completion removes them.
global dropperUpdateJobs
if (dropperUpdateJobs == undefined) do dropperUpdateJobs = #()

struct DropperUpdateJob (
    ownerApp,
    worker,
    senderWorker,
    runtimeFolderPath = "",
    currentVersion = "",
    stagingFolderPath = "",
    downloadFilePath = "",
    preparedEntryPath = "",
    latestVersion = "",
    outcome = "pending",
    failureStep = "check",
    keepStaging = false,
    completionThreadId = 0,
    workThreadId = 0,

    fn normalizeFolderPath folderPath = (
        return (trimRight (substituteString folderPath "/" "\\") "\\") + "\\"
    ),

    fn getVersionParts versionText = (
        local cleanedVersion = toLower (versionText as string)
        if (cleanedVersion.count > 0 and substring cleanedVersion 1 1 == "v") do (
            cleanedVersion = substring cleanedVersion 2 (cleanedVersion.count - 1)
        )
        local rawParts = filterString cleanedVersion ".-+_"
        local versionParts = #(0, 0, 0, 0)
        for partIndex = 1 to (amin rawParts.count versionParts.count) do (
            try (versionParts[partIndex] = rawParts[partIndex] as integer) catch (versionParts[partIndex] = 0)
        )
        return versionParts
    ),

    fn isNewerVersion candidateVersion currentVersion = (
        local candidateParts = getVersionParts candidateVersion
        local currentParts = getVersionParts currentVersion
        for partIndex = 1 to candidateParts.count do (
            if (candidateParts[partIndex] > currentParts[partIndex]) do return true
            if (candidateParts[partIndex] < currentParts[partIndex]) do return false
        )
        return false
    ),

    fn fileIsNonEmpty filePath = (
        if (not (dotNetClass "System.IO.File").Exists filePath) do return false
        try (return ((dotNetObject "System.IO.FileInfo" filePath).Length > 0)) catch (return false)
    ),

    fn filePathIsInsideFolder sourceFilePath rootFolderPath = (
        local normalizedFilePath = toLower ((dotNetClass "System.IO.Path").GetFullPath sourceFilePath)
        local normalizedRootPath = toLower (normalizeFolderPath ((dotNetClass "System.IO.Path").GetFullPath rootFolderPath))
        if (normalizedFilePath.count < normalizedRootPath.count) do return false
        return (substring normalizedFilePath 1 normalizedRootPath.count) == normalizedRootPath
    ),


    fn readManifestSetting manifestFilePath settingKey = (
        local manifestLines = (dotNetClass "System.IO.File").ReadAllLines manifestFilePath
        local inPackageSection = false
        for sourceLine in manifestLines do (
            local trimmedLine = trimLeft (trimRight (sourceLine as string))
            if (trimmedLine.count > 0) do (
                if (substring trimmedLine 1 1 == "[") then (
                    inPackageSection = toLower trimmedLine == "[package]"
                ) else if (inPackageSection) do (
                    local equalIndex = findString trimmedLine "="
                    if (equalIndex != undefined and equalIndex > 1) do (
                        if ((toLower (trimRight (substring trimmedLine 1 (equalIndex - 1)))) == toLower settingKey) do (
                            return trimLeft (substring trimmedLine (equalIndex + 1) -1)
                        )
                    )
                )
            )
        )
        return ""
    ),

    fn getFinalUrlWithDotNet sourceUrl = (
        local responseObject = undefined
        try (
            local requestObject = (dotNetClass "System.Net.WebRequest").Create sourceUrl
            requestObject.Method = "HEAD"
            requestObject.AllowAutoRedirect = true
            requestObject.UserAgent = "Dropper-3dsMax"
            requestObject.Timeout = 5000
            requestObject.ReadWriteTimeout = 5000
            responseObject = requestObject.GetResponse()
            local finalUrl = responseObject.ResponseUri.AbsoluteUri as string
            responseObject.Close()
            return finalUrl
        ) catch (
            try (if (responseObject != undefined) do responseObject.Close()) catch()
            return ""
        )
    ),

    fn getFinalUrlWithCurl sourceUrl = (
        local curlProcess = undefined
        try (
            local processInfo = dotNetObject "System.Diagnostics.ProcessStartInfo"
            processInfo.FileName = "curl.exe"
            processInfo.Arguments = "--location --fail --silent --show-error --proto =https --proto-redir =https --tlsv1.2 --connect-timeout 10 --max-time 60 --output NUL --write-out \"%{url_effective}\" \"" + sourceUrl + "\""
            processInfo.UseShellExecute = false
            processInfo.CreateNoWindow = true
            processInfo.WindowStyle = (dotNetClass "System.Diagnostics.ProcessWindowStyle").Hidden
            processInfo.RedirectStandardOutput = true
            processInfo.RedirectStandardError = true
            curlProcess = dotNetObject "System.Diagnostics.Process"
            curlProcess.StartInfo = processInfo
            if (not curlProcess.Start()) do return ""
            local curlDeadline = (dotNetClass "System.Diagnostics.Stopwatch").StartNew()
            local didCurlExit = false
            while (not didCurlExit and not senderWorker.CancellationPending and curlDeadline.ElapsedMilliseconds < 65000) do (
                didCurlExit = curlProcess.WaitForExit 100
            )
            if (not didCurlExit) do (
                try (curlProcess.Kill()) catch()
                try (curlProcess.Dispose()) catch()
                return ""
            )
            local finalUrl = curlProcess.StandardOutput.ReadToEnd() as string
            curlProcess.StandardError.ReadToEnd()
            local curlSucceeded = curlProcess.ExitCode == 0 and finalUrl != ""
            curlProcess.Dispose()
            curlProcess = undefined
            if (curlSucceeded) do return finalUrl
            return ""
        ) catch (
            try (if (curlProcess != undefined) do curlProcess.Dispose()) catch()
            return ""
        )
    ),

    fn getLatestReleaseData = (
        local latestReleaseUrl = "https://github.com/maxpkg-dev/Dropper/releases/latest"
        local finalUrl = getFinalUrlWithDotNet latestReleaseUrl
        if (senderWorker.CancellationPending) do return undefined
        if (finalUrl == "") do finalUrl = getFinalUrlWithCurl latestReleaseUrl
        if (finalUrl == "") do return undefined
        local expectedPrefix = "https://github.com/maxpkg-dev/dropper/releases/tag/"
        if (finalUrl.count <= expectedPrefix.count or (toLower (substring finalUrl 1 expectedPrefix.count)) != expectedPrefix) do return undefined
        local releaseMarker = "/releases/tag/"
        local markerIndex = findString (toLower finalUrl) releaseMarker
        if (markerIndex == undefined) do return undefined
        local releaseTag = substring finalUrl (markerIndex + releaseMarker.count) -1
        releaseTag = (dotNetClass "System.Uri").UnescapeDataString releaseTag
        if (releaseTag == "") do return undefined
        local latestVersion = releaseTag
        if (latestVersion.count > 0 and (toLower (substring latestVersion 1 1)) == "v") do latestVersion = substring latestVersion 2 (latestVersion.count - 1)
        if (not (dotNetClass "System.Text.RegularExpressions.Regex").IsMatch latestVersion "^\\d+\\.\\d+\\.\\d+$") do return undefined
        local packageFileName = "dropper@" + latestVersion + "@647fbcec-f70e-4305-92df-4f545e13354b.mzp"
        local packageUrl = "https://github.com/maxpkg-dev/Dropper/releases/download/" + releaseTag + "/" + packageFileName
        return #(latestVersion, packageUrl)
    ),

    fn downloadUpdateWithCurl sourceUrl destinationPath = (
        local curlProcess = undefined
        try (
            local processInfo = dotNetObject "System.Diagnostics.ProcessStartInfo"
            processInfo.FileName = "curl.exe"
            processInfo.Arguments = "--location --fail --silent --show-error --proto =https --proto-redir =https --tlsv1.2 --connect-timeout 10 --max-time 60 --output \"" + destinationPath + "\" \"" + sourceUrl + "\""
            processInfo.UseShellExecute = false
            processInfo.CreateNoWindow = true
            processInfo.WindowStyle = (dotNetClass "System.Diagnostics.ProcessWindowStyle").Hidden
            curlProcess = dotNetObject "System.Diagnostics.Process"
            curlProcess.StartInfo = processInfo
            if (not curlProcess.Start()) do return false
            local curlDeadline = (dotNetClass "System.Diagnostics.Stopwatch").StartNew()
            local didCurlExit = false
            while (not didCurlExit and not senderWorker.CancellationPending and curlDeadline.ElapsedMilliseconds < 65000) do (
                didCurlExit = curlProcess.WaitForExit 100
            )
            if (not didCurlExit) do (
                try (curlProcess.Kill()) catch()
                try (curlProcess.Dispose()) catch()
                try ((dotNetClass "System.IO.File").Delete destinationPath) catch()
                return false
            )
            local curlSucceeded = curlProcess.ExitCode == 0 and fileIsNonEmpty destinationPath
            curlProcess.Dispose()
            curlProcess = undefined
            return curlSucceeded
        ) catch (
            try (if (curlProcess != undefined) do curlProcess.Dispose()) catch()
            try (if ((dotNetClass "System.IO.File").Exists destinationPath) do (dotNetClass "System.IO.File").Delete destinationPath) catch()
            return false
        )
    ),

    fn downloadUpdatePackage sourceUrl destinationPath = (
        local responseObject = undefined
        local inputStream = undefined
        local outputStream = undefined
        try (
            if ((dotNetClass "System.IO.File").Exists destinationPath) do (dotNetClass "System.IO.File").Delete destinationPath
            local requestObject = (dotNetClass "System.Net.WebRequest").Create sourceUrl
            requestObject.Method = "GET"
            requestObject.AllowAutoRedirect = true
            requestObject.UserAgent = "Dropper-3dsMax"
            requestObject.Timeout = 10000
            requestObject.ReadWriteTimeout = 10000
            responseObject = requestObject.GetResponse()
            inputStream = responseObject.GetResponseStream()
            outputStream = (dotNetClass "System.IO.File").Create destinationPath
            local transferClock = (dotNetClass "System.Diagnostics.Stopwatch").StartNew()
            local transferBuffer = dotNetObject "System.Byte[]" 65536
            local readCount = 1
            while (readCount > 0) do (
                if (senderWorker.CancellationPending or transferClock.ElapsedMilliseconds > 60000) do throw "Update transfer interrupted."
                readCount = inputStream.Read transferBuffer 0 65536
                if (readCount > 0) do outputStream.Write transferBuffer 0 readCount
            )
            outputStream.Dispose()
            outputStream = undefined
            inputStream.Dispose()
            inputStream = undefined
            responseObject.Close()
            responseObject = undefined
            if (fileIsNonEmpty destinationPath) do return true
        ) catch (
            try (if (outputStream != undefined) do outputStream.Dispose()) catch()
            try (if (inputStream != undefined) do inputStream.Dispose()) catch()
            try (if (responseObject != undefined) do responseObject.Close()) catch()
        )
        try (if ((dotNetClass "System.IO.File").Exists destinationPath) do (dotNetClass "System.IO.File").Delete destinationPath) catch()
        if (senderWorker.CancellationPending) do return false
        return downloadUpdateWithCurl sourceUrl destinationPath
    ),


    fn cleanupStaging = (
        -- Both paths are unique job-owned children of the OS temporary directory.
        local tempRoot = (dotNetClass "System.IO.Path").GetTempPath()
        if (downloadFilePath != "" and filePathIsInsideFolder downloadFilePath tempRoot) do (
            try ((dotNetClass "System.IO.File").Delete downloadFilePath) catch()
        )
        if (not keepStaging and stagingFolderPath != "" and filePathIsInsideFolder stagingFolderPath tempRoot) do (
            try (
                if ((dotNetClass "System.IO.Directory").Exists stagingFolderPath) do (
                    (dotNetClass "System.IO.Directory").Delete stagingFolderPath true
                )
            ) catch()
        )
        return true
    ),

    fn prepareUpdate = (
        if (senderWorker.CancellationPending) do return "cancelled"
        local releaseData = getLatestReleaseData()
        if (senderWorker.CancellationPending) do return "cancelled"
        if (releaseData == undefined) do throw "Release check failed."
        latestVersion = releaseData[1]
        if (not isNewerVersion latestVersion currentVersion) do return "current"

        failureStep = "download"
        if (not downloadUpdatePackage releaseData[2] downloadFilePath) do (
            if (senderWorker.CancellationPending) do return "cancelled"
            throw "Download failed."
        )
        if (senderWorker.CancellationPending) do return "cancelled"
        failureStep = "package validation"
        (dotNetClass "System.IO.Compression.ZipFile").ExtractToDirectory downloadFilePath stagingFolderPath
        if (senderWorker.CancellationPending) do return "cancelled"
        local manifestFilePath = (dotNetClass "System.IO.Path").Combine stagingFolderPath "manifest.ini"
        if (not fileIsNonEmpty manifestFilePath) do throw "Manifest missing."
        if ((toLower (readManifestSetting manifestFilePath "packageGuid")) != "647fbcec-f70e-4305-92df-4f545e13354b") do throw "Package identity mismatch."
        if ((readManifestSetting manifestFilePath "version") != latestVersion) do throw "Package version mismatch."
        local entryRelativePath = readManifestSetting manifestFilePath "entry"
        if (entryRelativePath == "") do throw "Package entry missing."
        preparedEntryPath = (dotNetClass "System.IO.Path").GetFullPath ((dotNetClass "System.IO.Path").Combine stagingFolderPath entryRelativePath)
        if (not filePathIsInsideFolder preparedEntryPath stagingFolderPath) do throw "Package entry outside staging."
        if ((toLower ((dotNetClass "System.IO.Path").GetExtension preparedEntryPath)) != ".mse" or not fileIsNonEmpty preparedEntryPath) do throw "Compiled entry missing."
        return "ready"
    ),

    fn onDoWork workerSender eventArgs = (
        -- No app/controls, Max APIs, installation, or fileIn on this thread.
        senderWorker = workerSender
        workThreadId = (dotNetClass "System.Threading.Thread").CurrentThread.ManagedThreadId
        try (
            (dotNetClass "System.Net.ServicePointManager").SecurityProtocol = (dotNetClass "System.Net.SecurityProtocolType").Tls12
        ) catch()
        try (outcome = prepareUpdate()) catch (outcome = "error")
        if (workerSender.CancellationPending) do outcome = "cancelled"
        if (outcome != "ready") do cleanupStaging()
        eventArgs.Result = outcome
        return true
    ),

    fn onCompleted workerSender eventArgs = (
        completionThreadId = (dotNetClass "System.Threading.Thread").CurrentThread.ManagedThreadId
        try (
            if (eventArgs.Error != undefined) do outcome = "error"
            if (eventArgs.Cancelled or workerSender.CancellationPending) do outcome = "cancelled"
            if (ownerApp != undefined) do ownerApp.completeUpdateJob this
        ) catch (
            -- Do not let a MAXScript exception escape the .NET event boundary.
            format "Dropper: automatic update completion failed.\n"
        )
        cleanupStaging()
        ownerApp = undefined
        try (dotNet.removeAllEventHandlers workerSender) catch()
        try (workerSender.Dispose()) catch()
        worker = undefined
        senderWorker = undefined
        local jobIndex = findItem dropperUpdateJobs this
        if (jobIndex > 0) do deleteItem dropperUpdateJobs jobIndex
        return true
    ),

    fn start = (
        worker = dotNetObject "CSharpUtilities.SynchronizingBackgroundWorker"
        worker.WorkerSupportsCancellation = true
        dotNet.setLifetimeControl worker #mxs
        dotNet.addEventHandler worker "DoWork" onDoWork
        dotNet.addEventHandler worker "RunWorkerCompleted" onCompleted
        append dropperUpdateJobs this
        try (
            worker.RunWorkerAsync()
            return true
        ) catch (
            try (dotNet.removeAllEventHandlers worker) catch()
            try (worker.Dispose()) catch()
            worker = undefined
            local jobIndex = findItem dropperUpdateJobs this
            if (jobIndex > 0) do deleteItem dropperUpdateJobs jobIndex
            return false
        )
    ),

    fn cancelForClosedOwner = (
        -- Do not wait, detach callbacks or dispose a worker that is still running.
        ownerApp = undefined
        if (worker != undefined) do try (worker.CancelAsync()) catch()
        return true
    )
)
struct DropperAppManager (
    versionContent = "Unknown",
    entryFilePath = "",
    scriptFolderPath = "",
    iniFilePath = "",
    settingsData = undefined,
    mainForm = undefined,
    dropPanel = undefined,
    dropPanelImage = undefined,
    statusLabel = undefined,
    settingsButton = undefined,
    helpButton = undefined,
    logButton = undefined,
    logBorderPanel = undefined,
    logBox = undefined,
    helpForm = undefined,
    settingsForm = undefined,
    orientationForm = undefined,
    orientationCloseImage = undefined,
    settingsExtractNextCheck = undefined,
    settingsExtractFolderBox = undefined,
    settingsExtractBrowseButton = undefined,
    settingsRarExecutableBox = undefined,
    settingsImporterDialogsCheck = undefined,
    settingsRenameNodesCheck = undefined,
    settingsRenameMaterialsCheck = undefined,
    settingsUniqueLayerCheck = undefined,
    settingsOrientationPanelCheck = undefined,
    deferredDropTimer = undefined,
    deferredDropFilePaths = #(),
    updateJob = undefined,
    uiThreadId = 0,
    updateRestartTimer = undefined,
    pendingRestartEntryPath = "",
    idlePromotionTimer = undefined,
    logPromotionTimer = undefined,
    logPromotionLinks = #(),
    statusLinkUrl = "",
    isLogVisible = false,
    highestSeverity = 0,
    warningCount = 0,
    errorCount = 0,
    isBusy = false,
    isCancelRequested = false,
    isCurrentItemSkipped = false,
    dropPasswordSession = undefined,
    settingsPasswordList = undefined,
    isClosing = false,

    fn normalizeFolderPath folderPath = (
        if (folderPath == undefined or folderPath == "") do return ""
        local normalizedFolderPath = substituteString (folderPath as string) "/" "\\"
        if (normalizedFolderPath[normalizedFolderPath.count] != "\\") do normalizedFolderPath += "\\"
        return normalizedFolderPath
    ),

    fn readBooleanSetting iniSectionName settingKey defaultState = (
        local settingContent = getINISetting iniFilePath iniSectionName settingKey
        if (settingContent == "") do return defaultState
        return (toLower settingContent == "true")
    ),

    fn readIntegerSetting iniSectionName settingKey defaultNumber = (
        local settingContent = getINISetting iniFilePath iniSectionName settingKey
        if (settingContent == "") do return defaultNumber
        local parsedNumber = defaultNumber
        try (parsedNumber = settingContent as integer) catch (parsedNumber = defaultNumber)
        return parsedNumber
    ),

    fn themeBackgroundColor = (return (dotNetClass "System.Drawing.Color").FromArgb 15 4 35),
    fn themeSurfaceColor = (return (dotNetClass "System.Drawing.Color").FromArgb 34 12 61),
    fn themeInputColor = (return (dotNetClass "System.Drawing.Color").FromArgb 25 8 48),
    fn themeInputBorderColor = (return (dotNetClass "System.Drawing.Color").FromArgb 111 35 126),
    fn themeAccentColor = (return (dotNetClass "System.Drawing.Color").FromArgb 224 48 211),
    fn themeTextColor = (return (dotNetClass "System.Drawing.Color").FromArgb 246 229 255),
    fn themeMutedTextColor = (return (dotNetClass "System.Drawing.Color").FromArgb 203 158 225),

    fn applyFormTheme formControl = (
        formControl.BackColor = themeBackgroundColor()
        formControl.ForeColor = themeTextColor()
        return true
    ),

    fn applyButtonTheme buttonControl accentButton:false = (
        buttonControl.UseVisualStyleBackColor = false
        buttonControl.FlatStyle = (dotNetClass "System.Windows.Forms.FlatStyle").Flat
        buttonControl.FlatAppearance.BorderSize = 1
        buttonControl.FlatAppearance.BorderColor = themeAccentColor()
        buttonControl.BackColor = if accentButton then themeAccentColor() else themeSurfaceColor()
        buttonControl.ForeColor = themeTextColor()
        return true
    ),

    fn applyGroupTheme groupControl = (
        groupControl.BackColor = themeBackgroundColor()
        groupControl.ForeColor = themeMutedTextColor()
        return true
    ),

    fn applyTextInputTheme textControl = (
        textControl.BackColor = themeInputColor()
        textControl.ForeColor = themeTextColor()
        textControl.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").FixedSingle
        textControl.Multiline = true
        return true
    ),

    fn applyCheckBoxTheme checkControl = (
        checkControl.UseVisualStyleBackColor = true
        checkControl.Appearance = (dotNetClass "System.Windows.Forms.Appearance").Normal
        checkControl.FlatStyle = (dotNetClass "System.Windows.Forms.FlatStyle").Standard
        checkControl.TextAlign = (dotNetClass "System.Drawing.ContentAlignment").MiddleLeft
        checkControl.Padding = dotNetObject "System.Windows.Forms.Padding" 0
        checkControl.BackColor = themeBackgroundColor()
        checkControl.ForeColor = themeTextColor()
        return true
    ),

    fn onThemedCheckStateChanged senderObject eventArgs = (
        senderObject.BackColor = themeBackgroundColor()
        senderObject.Invalidate()
        return true
    ),

    fn applyLinkTheme linkControl = (
        linkControl.LinkColor = (dotNetClass "System.Drawing.Color").FromArgb 241 86 220
        linkControl.ActiveLinkColor = (dotNetClass "System.Drawing.Color").FromArgb 255 155 235
        linkControl.VisitedLinkColor = (dotNetClass "System.Drawing.Color").FromArgb 190 112 225
        return true
    ),

    fn readPackageVersionFromIni sourceIniFile sectionName settingKey = (
        if (not (dotNetClass "System.IO.File").Exists sourceIniFile) do return ""
        local resolvedVersion = ""
        try (resolvedVersion = getINISetting sourceIniFile sectionName settingKey) catch (resolvedVersion = "")
        if (resolvedVersion == undefined) do resolvedVersion = ""
        return resolvedVersion
    ),

    fn resolvePackageVersion = (
        local resolvedVersion = readPackageVersionFromIni (scriptFolderPath + "manifest.ini") "package" "version"
        if (resolvedVersion == "") do (
            resolvedVersion = readPackageVersionFromIni (scriptFolderPath + "maxpkg-packager.ini") "settings" "version"
        )
        if (resolvedVersion == "") do resolvedVersion = "Unknown"
        return resolvedVersion
    ),

    fn createGuidString = (
        local guidClass = dotNetClass "System.Guid"
        local guidInstance = guidClass.NewGuid()
        return (guidInstance.ToString "N")
    ),

    fn canWriteSettingsFolder = (
        local probeFilePath = scriptFolderPath + ".dropper-write-probe-" + createGuidString() + ".tmp"
        local isWritable = false
        try (
            (dotNetClass "System.IO.File").WriteAllText probeFilePath "Dropper"
            isWritable = (dotNetClass "System.IO.File").Exists probeFilePath
        ) catch (
            isWritable = false
        )
        try (
            if ((dotNetClass "System.IO.File").Exists probeFilePath) do (
                (dotNetClass "System.IO.File").Delete probeFilePath
            )
        ) catch()
        return isWritable
    ),

    fn loadSettings = (
        settingsData = DropperSettingsData()
        if ((dotNetClass "System.IO.File").Exists iniFilePath) do (
            settingsData.extractNextToArchive = readBooleanSetting "Archive" "ExtractNextToArchive" true
            settingsData.customExtractFolder = getINISetting iniFilePath "Archive" "CustomExtractFolder"
            settingsData.customRarExecutable = getINISetting iniFilePath "Archive" "CustomRarExecutable"
            settingsData.showImporterDialogs = readBooleanSetting "Import" "ShowImporterDialogs" false
            settingsData.renameDuplicateNodes = readBooleanSetting "SafeMerge" "RenameDuplicateNodes" true
            settingsData.renameDuplicateMaterials = readBooleanSetting "SafeMerge" "RenameDuplicateMaterials" true
            settingsData.createUniqueLayer = readBooleanSetting "SafeMerge" "CreateUniqueLayer" false
            settingsData.neverShowOrientationPanel = readBooleanSetting "Interface" "NeverShowOrientationPanel" false
            settingsData.windowX = readIntegerSetting "Window" "X" -1
            settingsData.windowY = readIntegerSetting "Window" "Y" -1
        )
        return settingsData
    ),

    fn saveSettings = (
        if (settingsData == undefined) do return false
        if (not canWriteSettingsFolder()) do return false

        local temporaryIniPath = scriptFolderPath + ".Dropper-" + createGuidString() + ".ini"
        try (
            if ((dotNetClass "System.IO.File").Exists iniFilePath) do (
                (dotNetClass "System.IO.File").Copy iniFilePath temporaryIniPath true
            )
            setINISetting temporaryIniPath "Archive" "ExtractNextToArchive" (settingsData.extractNextToArchive as string)
            setINISetting temporaryIniPath "Archive" "CustomExtractFolder" settingsData.customExtractFolder
            setINISetting temporaryIniPath "Archive" "CustomRarExecutable" settingsData.customRarExecutable
            setINISetting temporaryIniPath "Import" "ShowImporterDialogs" (settingsData.showImporterDialogs as string)
            setINISetting temporaryIniPath "SafeMerge" "RenameDuplicateNodes" (settingsData.renameDuplicateNodes as string)
            setINISetting temporaryIniPath "SafeMerge" "RenameDuplicateMaterials" (settingsData.renameDuplicateMaterials as string)
            setINISetting temporaryIniPath "SafeMerge" "CreateUniqueLayer" (settingsData.createUniqueLayer as string)
            setINISetting temporaryIniPath "Interface" "NeverShowOrientationPanel" (settingsData.neverShowOrientationPanel as string)
            setINISetting temporaryIniPath "Window" "X" (settingsData.windowX as string)
            setINISetting temporaryIniPath "Window" "Y" (settingsData.windowY as string)
            (dotNetClass "System.IO.File").Copy temporaryIniPath iniFilePath true
            (dotNetClass "System.IO.File").Delete temporaryIniPath
        ) catch (
            try (
                if ((dotNetClass "System.IO.File").Exists temporaryIniPath) do (
                    (dotNetClass "System.IO.File").Delete temporaryIniPath
                )
            ) catch()
            return false
        )
        return true
    ),

    fn getLogColor severityLevel = (
        local colorClass = dotNetClass "System.Drawing.Color"
        case severityLevel of (
            1: return (colorClass.FromArgb 80 190 110)
            2: return (colorClass.FromArgb 235 165 55)
            3: return (colorClass.FromArgb 230 80 80)
            default: return themeTextColor()
        )
    ),

    fn updateLogButton = (
        if (logButton == undefined) do return false
        local buttonCaption = if isLogVisible then "Hide Log" else "Show Log"
        if (warningCount > 0 or errorCount > 0) do (
            buttonCaption += " (" + (warningCount as string) + "/" + (errorCount as string) + ")"
        )
        logButton.Text = buttonCaption
        logButton.ForeColor = getLogColor highestSeverity
        return true
    ),

    fn restartIdlePromotionTimer = (
        if (isClosing or idlePromotionTimer == undefined) do return false
        try (
            idlePromotionTimer.Stop()
            idlePromotionTimer.Start()
            return true
        ) catch (
            return false
        )
    ),

    fn addLog messageContent severityLevel:0 = (
        local severityPrefix = case severityLevel of (
            1: "[SUCCESS] "
            2: "[WARNING] "
            3: "[ERROR] "
            default: "[INFO] "
        )
        if (severityLevel == 2) do warningCount += 1
        if (severityLevel == 3) do errorCount += 1
        if (severityLevel > highestSeverity) do highestSeverity = severityLevel
        if (logBox != undefined) do (
            logBox.SelectionStart = logBox.TextLength
            logBox.SelectionLength = 0
            logBox.SelectionColor = getLogColor severityLevel
            logBox.AppendText (severityPrefix + messageContent + "\r\n")
            logBox.SelectionStart = logBox.TextLength
            logBox.ScrollToCaret()
        )
        updateLogButton()
        return true
    ),

    fn boost = (
        if (((maxVersion())[1] / 1000) >= 13) do windows.processPostedMessages()
        return true
    ),

    fn setStatus messageContent = (
        restartIdlePromotionTimer()
        statusLinkUrl = ""
        if (statusLabel != undefined) do (
            statusLabel.Text = messageContent
            statusLabel.SelectAll()
            statusLabel.SelectionColor = themeTextColor()
            statusLabel.SelectionFont = statusLabel.Font
            statusLabel.Select 0 0
            statusLabel.Cursor = (dotNetClass "System.Windows.Forms.Cursors").Default
            statusLabel.Refresh()
        )
        return true
    ),

    -- Saved archive passwords live in one file beside the settings. The whole file is encrypted with
    -- Windows DPAPI for the current Windows user, so it cannot be read as text or on another computer.
    fn getPasswordStorePath = (
        return (scriptFolderPath + "Dropper.passwords.dat")
    ),

    fn getProtectedDataClass = (
        try (dotNet.loadAssembly "System.Security") catch()
        return (dotNetClass "System.Security.Cryptography.ProtectedData")
    ),

    fn getPasswordStoreEntropy = (
        return ((dotNetClass "System.Text.Encoding").UTF8.GetBytes "Dropper.ArchivePasswords.v1")
    ),

    -- A store field is "b" plus Base64, so no field is ever empty and no text can break the line format.
    fn encodeStoreField fieldText = (
        if (fieldText == undefined or fieldText == "") do return "b"
        return ("b" + (dotNetClass "System.Convert").ToBase64String ((dotNetClass "System.Text.Encoding").UTF8.GetBytes fieldText))
    ),

    fn decodeStoreField fieldText = (
        if (fieldText == undefined or fieldText.count < 2) do return ""
        return ((dotNetClass "System.Text.Encoding").UTF8.GetString ((dotNetClass "System.Convert").FromBase64String (substring fieldText 2 -1)))
    ),

    fn isSamePassword firstText secondText = (
        return ((dotNetClass "System.String").CompareOrdinal firstText secondText == 0)
    ),

    -- Returns DropperSavedPasswordData records, the most recently used first. Never logs a password.
    fn loadSavedPasswords = (
        local savedPasswords = #()
        local storePath = getPasswordStorePath()
        if (not (dotNetClass "System.IO.File").Exists storePath) do return savedPasswords
        try (
            local protectedDataClass = getProtectedDataClass()
            local encryptedBytes = (dotNetClass "System.IO.File").ReadAllBytes storePath
            local plainBytes = protectedDataClass.Unprotect encryptedBytes (getPasswordStoreEntropy()) (dotNetClass "System.Security.Cryptography.DataProtectionScope").CurrentUser
            local plainText = (dotNetClass "System.Text.Encoding").UTF8.GetString plainBytes
            plainBytes = undefined
            for recordLine in (filterString plainText "\n") do (
                local recordFields = filterString recordLine "|"
                if (recordFields.count >= 4 and recordFields[1] == "v1") do (
                    local passwordText = decodeStoreField recordFields[2]
                    if (passwordText != "") do append savedPasswords (DropperSavedPasswordData passwordText:passwordText labelText:(decodeStoreField recordFields[3]) dateText:(decodeStoreField recordFields[4]))
                )
            )
            plainText = undefined
        ) catch (
            addLog "Saved archive passwords could not be read for this Windows user." severityLevel:2
            savedPasswords = #()
        )
        return savedPasswords
    ),

    fn saveSavedPasswords savedPasswords = (
        local storePath = getPasswordStorePath()
        local fileClass = dotNetClass "System.IO.File"
        if (savedPasswords.count == 0) do (
            try (if (fileClass.Exists storePath) do fileClass.Delete storePath) catch (return false)
            return true
        )
        local temporaryStorePath = scriptFolderPath + ".Dropper-" + createGuidString() + ".dat"
        try (
            local plainText = ""
            for savedPassword in savedPasswords do (
                plainText += "v1|" + (encodeStoreField savedPassword.passwordText) + "|" + (encodeStoreField savedPassword.labelText) + "|" + (encodeStoreField savedPassword.dateText) + "\n"
            )
            local plainBytes = (dotNetClass "System.Text.Encoding").UTF8.GetBytes plainText
            plainText = undefined
            local encryptedBytes = (getProtectedDataClass()).Protect plainBytes (getPasswordStoreEntropy()) (dotNetClass "System.Security.Cryptography.DataProtectionScope").CurrentUser
            plainBytes = undefined
            fileClass.WriteAllBytes temporaryStorePath encryptedBytes
            fileClass.Copy temporaryStorePath storePath true
            fileClass.Delete temporaryStorePath
        ) catch (
            try (if (fileClass.Exists temporaryStorePath) do fileClass.Delete temporaryStorePath) catch()
            addLog "Dropper could not save the archive password." severityLevel:2
            return false
        )
        return true
    ),

    -- Puts the password first in the saved list, labelled with the archive it opened last.
    fn rememberPassword passwordText archiveFileName = (
        if (passwordText == undefined or passwordText == "") do return false
        local savedPasswords = loadSavedPasswords()
        for passwordIndex = savedPasswords.count to 1 by -1 do (
            if (isSamePassword savedPasswords[passwordIndex].passwordText passwordText) do deleteItem savedPasswords passwordIndex
        )
        local dateText = (dotNetClass "System.DateTime").Now.ToString "yyyy-MM-dd"
        insertItem (DropperSavedPasswordData passwordText:passwordText labelText:archiveFileName dateText:dateText) savedPasswords 1
        while (savedPasswords.count > 50) do deleteItem savedPasswords savedPasswords.count
        return (saveSavedPasswords savedPasswords)
    ),

    fn getRandomPromotionData = (
        local promotionIndex = random 1 8
        case promotionIndex of (
            1: return #("Donate", "https://store.payproglobal.com/checkout?products[1][id]=137852")
            2: return #("Visit maxpkg.dev", "https://maxpkg.dev")
            3: return #("Visit 3dground.net", "https://3dground.net")
            4: return #("More scripts on maxpkg.dev", "https://maxpkg.dev")
            5: return #("Support 3DGROUND on Patreon", "https://www.patreon.com/3dground")
            6: return #("Try Prune Scene", "https://3dground.net/en/prod/prune-scene-2180817")
            7: return #("Try Model Packer", "https://3dground.net/en/prod/model-packer-3091668")
            8: return #("Try CopyTo Pro", "https://3dground.net/en/prod/copyto-pro-3201577")
        )
    ),

    fn addPromotionLog promotionData = (
        if (logBox == undefined or promotionData == undefined or promotionData.count < 2) do return false
        logBox.SelectionStart = logBox.TextLength
        logBox.SelectionLength = 0
        logBox.SelectionColor = getLogColor 0
        logBox.SelectionFont = logBox.Font
        logBox.AppendText "[INFO] "
        local linkStart = logBox.TextLength
        logBox.SelectionColor = themeAccentColor()
        logBox.SelectionFont = dotNetObject "System.Drawing.Font" logBox.Font (dotNetClass "System.Drawing.FontStyle").Underline
        logBox.AppendText promotionData[1]
        append logPromotionLinks #(linkStart, promotionData[1].count, promotionData[2])
        logBox.SelectionColor = getLogColor 0
        logBox.SelectionFont = logBox.Font
        logBox.AppendText "\r\n"
        logBox.SelectionStart = logBox.TextLength
        logBox.ScrollToCaret()
        return true
    ),

    fn showRandomStatusPromotion prefixContent:"" = (
        if (statusLabel == undefined) do return false
        local promotionData = getRandomPromotionData()
        statusLinkUrl = promotionData[2]
        statusLabel.Text = prefixContent + promotionData[1]
        statusLabel.SelectAll()
        statusLabel.SelectionColor = themeAccentColor()
        statusLabel.SelectionFont = dotNetObject "System.Drawing.Font" statusLabel.Font (dotNetClass "System.Drawing.FontStyle").Underline
        statusLabel.Select 0 0
        statusLabel.Cursor = (dotNetClass "System.Windows.Forms.Cursors").Hand
        restartIdlePromotionTimer()
        return true
    ),

    fn onIdlePromotionTimerTick senderObject eventArgs = (
        if (not isClosing and not isBusy) do showRandomStatusPromotion()
        return true
    ),

    fn onLogPromotionTimerTick senderObject eventArgs = (
        if (isClosing) do return false
        local promotionData = getRandomPromotionData()
        addPromotionLog promotionData
        return true
    ),

    fn onStatusLinkClick senderObject eventArgs = (
        restartIdlePromotionTimer()
        if (statusLinkUrl == "") do return false
        ShellLaunch statusLinkUrl ""
        return true
    ),

    fn onLogLinkClicked senderObject linkClickedArgs = (
        restartIdlePromotionTimer()
        local clickedAddress = linkClickedArgs.LinkText as string
        if (clickedAddress == "") do return false
        local resolvedAddress = clickedAddress
        for promotionIndex in 1 to 8 while (resolvedAddress == clickedAddress) do (
            local promotionData = case promotionIndex of (
                1: #("Donate", "https://store.payproglobal.com/checkout?products[1][id]=137852")
                2: #("Visit maxpkg.dev", "https://maxpkg.dev")
                3: #("Visit 3dground.net", "https://3dground.net")
                4: #("More scripts on maxpkg.dev", "https://maxpkg.dev")
                5: #("Support 3DGROUND on Patreon", "https://www.patreon.com/3dground")
                6: #("Try Prune Scene", "https://3dground.net/en/prod/prune-scene-2180817")
                7: #("Try Model Packer", "https://3dground.net/en/prod/model-packer-3091668")
                8: #("Try CopyTo Pro", "https://3dground.net/en/prod/copyto-pro-3201577")
            )
            if (clickedAddress == promotionData[1]) do resolvedAddress = promotionData[2]
        )
        ShellLaunch resolvedAddress ""
        return true
    ),

    fn onLogMouseUp senderObject mouseEventArgs = (
        local characterIndex = senderObject.GetCharIndexFromPosition mouseEventArgs.Location
        for promotionLink in logPromotionLinks do (
            if (characterIndex >= promotionLink[1] and characterIndex < (promotionLink[1] + promotionLink[2])) do (
                ShellLaunch promotionLink[3] ""
                return true
            )
        )
        return false
    ),

    fn isMainFormVisible = (
        if (mainForm == undefined) do return false
        try (return (not mainForm.IsDisposed and mainForm.Visible)) catch (return false)
    ),

    fn restoreWindowPosition = (
        local screenClass = dotNetClass "System.Windows.Forms.Screen"
        local desiredX = settingsData.windowX
        local desiredY = settingsData.windowY
        local candidateRectangle = dotNetObject "System.Drawing.Rectangle" desiredX desiredY mainForm.Width mainForm.Height
        local isOnScreen = false
        for screenInfo in screenClass.AllScreens while (not isOnScreen) do (
            if (screenInfo.WorkingArea.IntersectsWith candidateRectangle) do isOnScreen = true
        )
        mainForm.StartPosition = (dotNetClass "System.Windows.Forms.FormStartPosition").Manual
        if (desiredX >= 0 and desiredY >= 0 and isOnScreen) then (
            mainForm.Location = dotNetObject "System.Drawing.Point" desiredX desiredY
        ) else (
            local primaryArea = screenClass.PrimaryScreen.WorkingArea
            mainForm.Location = dotNetObject "System.Drawing.Point" (primaryArea.Left + 40) (primaryArea.Top + 80)
        )
        return true
    ),

    fn rememberWindowPosition = (
        if (mainForm == undefined or settingsData == undefined) do return false
        try (
            if (mainForm.WindowState == (dotNetClass "System.Windows.Forms.FormWindowState").Normal) do (
                settingsData.windowX = mainForm.Left
                settingsData.windowY = mainForm.Top
            )
        ) catch()
        return saveSettings()
    ),

    fn toggleLog = (
        if (mainForm == undefined or logBox == undefined or logBorderPanel == undefined) do return false
        isLogVisible = not isLogVisible
        logBorderPanel.Visible = isLogVisible
        mainForm.ClientSize = dotNetObject "System.Drawing.Size" 360 (if isLogVisible then 555 else 275)
        updateLogButton()
        return true
    ),

    fn onToggleLog senderObject eventArgs = (
        restartIdlePromotionTimer()
        toggleLog()
    ),

    fn onDropPanelDragEnter senderObject dragEventArgs = (
        restartIdlePromotionTimer()
        local dataFormatsClass = dotNetClass "System.Windows.Forms.DataFormats"
        if (dragEventArgs.Data.GetDataPresent dataFormatsClass.FileDrop) then (
            dragEventArgs.Effect = (dotNetClass "System.Windows.Forms.DragDropEffects").Copy
        ) else (
            dragEventArgs.Effect = (dotNetClass "System.Windows.Forms.DragDropEffects").None
        )
    ),


    fn positionOrientationForm = (
        if (mainForm == undefined or orientationForm == undefined) do return false
        try (
            if (mainForm.IsDisposed or orientationForm.IsDisposed) do return false
            local clientTopLeft = mainForm.PointToScreen (dotNetObject "System.Drawing.Point" 0 0)
            orientationForm.Location = dotNetObject "System.Drawing.Point" (mainForm.Right - 6) clientTopLeft.Y
            return true
        ) catch (
            return false
        )
    ),

    fn onMainFormLocationChanged senderObject eventArgs = (
        positionOrientationForm()
        return true
    ),

    fn onOrientationFormClosed senderObject eventArgs = (
        if (orientationCloseImage != undefined) do try (orientationCloseImage.Dispose()) catch()
        orientationCloseImage = undefined
        orientationForm = undefined
        return true
    ),

    fn setExactEulerRotation sceneNode xAngle yAngle zAngle = (
        try (
            if (classOf sceneNode.rotation.controller != Euler_XYZ) do (
                sceneNode.rotation.controller = Euler_XYZ()
            )
            sceneNode.rotation.controller.x_rotation = xAngle
            sceneNode.rotation.controller.y_rotation = yAngle
            sceneNode.rotation.controller.z_rotation = zAngle
            return true
        ) catch (
            sceneNode.rotation = eulerAngles xAngle yAngle zAngle
            return false
        )
    ),

    fn hasSelectedAncestor sceneNode selectedNodes = (
        local ancestorNode = sceneNode.parent
        while (ancestorNode != undefined) do (
            if ((findItem selectedNodes ancestorNode) > 0) do return true
            ancestorNode = ancestorNode.parent
        )
        return false
    ),

    fn orientSelectedObjects orientationType = (
        restartIdlePromotionTimer()
        if (selection.count == 0) do (
            setStatus "Select one or more objects"
            return false
        )
        local targetAngles = case orientationType of (
            #front: #(90.0, 0.0, 0.0)
            #left: #(-90.0, -180.0, 90.0)
            #top: #(0.0, 0.0, 0.0)
            default: undefined
        )
        if (targetAngles == undefined) do return false
        local selectedNodes = selection as array
        if (selectedNodes.count == 1) do (
            undo "Orient Dropper selection" on (
                setExactEulerRotation selectedNodes[1] targetAngles[1] targetAngles[2] targetAngles[3]
            )
            try (max tool zoomextents all) catch()
            redrawViews()
            return true
        )
        local originalTransforms = for sceneNode in selectedNodes collect sceneNode.transform
        local collectiveCenter = [0, 0, 0]
        for originalTransform in originalTransforms do collectiveCenter += originalTransform.row4
        collectiveCenter /= originalTransforms.count
        local currentRotationMatrix = selectedNodes[1].transform.rotationPart as matrix3
        local targetRotationMatrix = case orientationType of (
            #front: matrix3 [1, 0, 0] [0, 0, 1] [0, -1, 0] [0, 0, 0]
            #left: matrix3 [0, -1, 0] [0, 0, 1] [-1, 0, 0] [0, 0, 0]
            #top: matrix3 [1, 0, 0] [0, 1, 0] [0, 0, 1] [0, 0, 0]
        )
        local deltaRotationMatrix = (inverse currentRotationMatrix) * targetRotationMatrix
        local pivotDeltaMatrix = (transMatrix (-collectiveCenter)) * deltaRotationMatrix * (transMatrix collectiveCenter)
        undo "Orient Dropper selection" on (
            for nodeIndex = 1 to selectedNodes.count do (
                if (not hasSelectedAncestor selectedNodes[nodeIndex] selectedNodes) do (
                    selectedNodes[nodeIndex].transform = originalTransforms[nodeIndex] * pivotDeltaMatrix
                )
            )
            select selectedNodes
        )
        try (max tool zoomextents all) catch()
        redrawViews()
        return true
    ),

    fn onOrientFront senderObject eventArgs = (return orientSelectedObjects #front),
    fn onOrientLeft senderObject eventArgs = (return orientSelectedObjects #left),
    fn onOrientTop senderObject eventArgs = (return orientSelectedObjects #top),

    fn onCloseOrientationForm senderObject eventArgs = (
        if (orientationForm != undefined) do orientationForm.Close()
        return true
    ),

    fn showOrientationForm = (
        if (orientationForm != undefined) do try (orientationForm.Close()) catch()
        orientationForm = dotNetObject "System.Windows.Forms.Form"
        orientationForm.Text = "Dropper Views"
        orientationForm.AutoScaleMode = (dotNetClass "System.Windows.Forms.AutoScaleMode").None
        orientationForm.FormBorderStyle = (dotNetClass "System.Windows.Forms.FormBorderStyle").None
        orientationForm.ClientSize = dotNetObject "System.Drawing.Size" 74 132
        orientationForm.MinimumSize = dotNetObject "System.Drawing.Size" 74 132
        orientationForm.MaximumSize = dotNetObject "System.Drawing.Size" 74 132
        orientationForm.ShowInTaskbar = false
        orientationForm.TopMost = true
        orientationForm.StartPosition = (dotNetClass "System.Windows.Forms.FormStartPosition").Manual
        applyFormTheme orientationForm

        local closeOrientationButton = dotNetObject "System.Windows.Forms.Button"
        closeOrientationButton.Text = ""
        closeOrientationButton.Location = dotNetObject "System.Drawing.Point" 50 4
        closeOrientationButton.Size = dotNetObject "System.Drawing.Size" 20 20
        closeOrientationButton.TabStop = false
        closeOrientationButton.Padding = dotNetObject "System.Windows.Forms.Padding" 0 0 0 0
        closeOrientationButton.Margin = dotNetObject "System.Windows.Forms.Padding" 0 0 0 0
        closeOrientationButton.TextImageRelation = (dotNetClass "System.Windows.Forms.TextImageRelation").Overlay
        applyButtonTheme closeOrientationButton
        local closeIconPath = scriptFolderPath + "assets\\lucide-x.png"
        if ((dotNetClass "System.IO.File").Exists closeIconPath) do (
            local sourceCloseImage = undefined
            try (
                sourceCloseImage = (dotNetClass "System.Drawing.Image").FromFile closeIconPath
                orientationCloseImage = dotNetObject "System.Drawing.Bitmap" sourceCloseImage
                closeOrientationButton.BackgroundImage = orientationCloseImage
                closeOrientationButton.BackgroundImageLayout = (dotNetClass "System.Windows.Forms.ImageLayout").Center
            ) catch (
                orientationCloseImage = undefined
            )
            if (sourceCloseImage != undefined) do try (sourceCloseImage.Dispose()) catch()
        )
        orientationForm.Controls.Add closeOrientationButton

        local frontButton = dotNetObject "System.Windows.Forms.Button"
        frontButton.Text = "Front"
        frontButton.Location = dotNetObject "System.Drawing.Point" 4 30
        frontButton.Size = dotNetObject "System.Drawing.Size" 66 30
        applyButtonTheme frontButton
        orientationForm.Controls.Add frontButton

        local leftButton = dotNetObject "System.Windows.Forms.Button"
        leftButton.Text = "Left"
        leftButton.Location = dotNetObject "System.Drawing.Point" 4 64
        leftButton.Size = dotNetObject "System.Drawing.Size" 66 30
        applyButtonTheme leftButton
        orientationForm.Controls.Add leftButton

        local topButton = dotNetObject "System.Windows.Forms.Button"
        topButton.Text = "Top"
        topButton.Location = dotNetObject "System.Drawing.Point" 4 98
        topButton.Size = dotNetObject "System.Drawing.Size" 66 30
        applyButtonTheme topButton
        orientationForm.Controls.Add topButton

        dotNet.addEventHandler closeOrientationButton "Click" onCloseOrientationForm
        dotNet.addEventHandler frontButton "Click" onOrientFront
        dotNet.addEventHandler leftButton "Click" onOrientLeft
        dotNet.addEventHandler topButton "Click" onOrientTop
        dotNet.addEventHandler orientationForm "FormClosed" onOrientationFormClosed
        dotNet.setLifetimeControl closeOrientationButton #dotnet
        dotNet.setLifetimeControl frontButton #dotnet
        dotNet.setLifetimeControl leftButton #dotnet
        dotNet.setLifetimeControl topButton #dotnet
        orientationForm.Show mainForm
        orientationForm.ClientSize = dotNetObject "System.Drawing.Size" 74 132
        positionOrientationForm()
        return true
    ),

    fn openWebAddress webAddress = (		
		ShellLaunch webAddress ""		
        return true
    ),

    fn onOpen3DGround senderObject eventArgs = (return openWebAddress "https://3dground.net"),
    fn onOpenMaxPkg senderObject eventArgs = (return openWebAddress "https://maxpkg.dev"),
    fn onDonate senderObject eventArgs = (return openWebAddress "https://store.payproglobal.com/checkout?products[1][id]=137852"),

    fn getVersionParts versionText = (
        local cleanedVersion = toLower (versionText as string)
        if (cleanedVersion.count > 0 and substring cleanedVersion 1 1 == "v") do (
            cleanedVersion = substring cleanedVersion 2 (cleanedVersion.count - 1)
        )
        local rawParts = filterString cleanedVersion ".-+_"
        local versionParts = #(0, 0, 0, 0)
        for partIndex = 1 to (amin rawParts.count versionParts.count) do (
            try (versionParts[partIndex] = rawParts[partIndex] as integer) catch (versionParts[partIndex] = 0)
        )
        return versionParts
    ),

    fn isNewerVersion candidateVersion currentVersion = (
        local candidateParts = getVersionParts candidateVersion
        local currentParts = getVersionParts currentVersion
        for partIndex = 1 to candidateParts.count do (
            if (candidateParts[partIndex] > currentParts[partIndex]) do return true
            if (candidateParts[partIndex] < currentParts[partIndex]) do return false
        )
        return false
    ),

    fn fileIsNonEmpty filePath = (
        if (not (dotNetClass "System.IO.File").Exists filePath) do return false
        try (return ((dotNetObject "System.IO.FileInfo" filePath).Length > 0)) catch (return false)
    ),

    fn filePathIsInsideFolder sourceFilePath rootFolderPath = (
        local normalizedFilePath = toLower ((dotNetClass "System.IO.Path").GetFullPath sourceFilePath)
        local normalizedRootPath = toLower (normalizeFolderPath ((dotNetClass "System.IO.Path").GetFullPath rootFolderPath))
        if (normalizedFilePath.count < normalizedRootPath.count) do return false
        return (substring normalizedFilePath 1 normalizedRootPath.count) == normalizedRootPath
    ),

    fn isInstalledPackageRuntime = (
        if (entryFilePath == undefined or entryFilePath == "") do return false
        local normalizedEntryPath = toLower ((dotNetClass "System.IO.Path").GetFullPath entryFilePath)
        if ((toLower ((dotNetClass "System.IO.Path").GetExtension normalizedEntryPath)) != ".mse") do return false
        local runtimeFolderPath = normalizeFolderPath ((dotNetClass "System.IO.Path").GetDirectoryName normalizedEntryPath)
        local packageGuid = "647fbcec-f70e-4305-92df-4f545e13354b"
        local expectedRuntimeFolder = normalizeFolderPath ((dotNetClass "System.IO.Path").Combine (getDir #temp) packageGuid)
        if ((toLower runtimeFolderPath) != (toLower expectedRuntimeFolder)) do return false
        local manifestPath = runtimeFolderPath + "manifest.ini"
        if (not (dotNetClass "System.IO.File").Exists manifestPath) do return false
        if ((toLower (getINISetting manifestPath "package" "packageGuid")) != packageGuid) do return false
        local packageVersion = getINISetting manifestPath "package" "version"
        if (packageVersion == undefined or not (dotNetClass "System.Text.RegularExpressions.Regex").IsMatch packageVersion "^\\d+\\.\\d+\\.\\d+$") do return false
        local packageEntry = getINISetting manifestPath "package" "entry"
        if (packageEntry == undefined or packageEntry == "") do return false
        local manifestEntryPath = toLower ((dotNetClass "System.IO.Path").GetFullPath ((dotNetClass "System.IO.Path").Combine runtimeFolderPath packageEntry))
        return normalizedEntryPath == manifestEntryPath
    ),

    fn installPreparedUpdate updateTask = (
        local stagedRoot = normalizeFolderPath updateTask.stagingFolderPath
        local stagedManifest = stagedRoot + "manifest.ini"
        if ((getINISetting stagedManifest "package" "version") != updateTask.latestVersion) do throw "Update manifest changed."
        if ((toLower (getINISetting stagedManifest "package" "packageGuid")) != "647fbcec-f70e-4305-92df-4f545e13354b") do throw "Update identity changed."
        if (not isNewerVersion updateTask.latestVersion (resolvePackageVersion())) do return ""
        local entryRelativePath = getINISetting stagedManifest "package" "entry"
        local destinationEntry = (dotNetClass "System.IO.Path").GetFullPath ((dotNetClass "System.IO.Path").Combine scriptFolderPath entryRelativePath)
        if (not filePathIsInsideFolder destinationEntry scriptFolderPath or toLower destinationEntry != toLower entryFilePath) do throw "Update entry changed."

        local fileClass = dotNetClass "System.IO.File"
        local directoryClass = dotNetClass "System.IO.Directory"
        local pathClass = dotNetClass "System.IO.Path"
        local sourceFiles = directoryClass.GetFiles updateTask.stagingFolderPath "*" (dotNetClass "System.IO.SearchOption").AllDirectories
        local excludedFiles = #("mzp.run", "mzp.run.ms", "_install.ms", "_uninstall.ms", "dropper.ini", "dropper.passwords.dat")
        local copyPlan = #()
        local metadataPlan = #()
        local backupRoot = stagedRoot + ".rollback"
        directoryClass.CreateDirectory backupRoot
        for sourceFilePath in sourceFiles do (
            local fileNameLower = toLower (pathClass.GetFileName sourceFilePath)
            if ((findItem excludedFiles fileNameLower) == 0) do (
                local relativeFilePath = substring sourceFilePath (stagedRoot.count + 1) -1
                local destinationFilePath = pathClass.GetFullPath (pathClass.Combine scriptFolderPath relativeFilePath)
                if (not filePathIsInsideFolder destinationFilePath scriptFolderPath) do throw "Unsafe update destination."
                local backupFilePath = pathClass.Combine backupRoot relativeFilePath
                local existedBefore = fileClass.Exists destinationFilePath
                if (existedBefore) do (
                    directoryClass.CreateDirectory (pathClass.GetDirectoryName backupFilePath)
                    fileClass.Copy destinationFilePath backupFilePath true
                )
                local fileRecord = #(sourceFilePath, destinationFilePath, backupFilePath, existedBefore)
                if (fileNameLower == "manifest.ini" or fileNameLower == "manifest.json") then (
                    append metadataPlan fileRecord
                ) else (
                    append copyPlan fileRecord
                )
            )
        )
        join copyPlan metadataPlan
        local attemptedCount = 0
        try (
            for fileRecord in copyPlan do (
                attemptedCount += 1
                directoryClass.CreateDirectory (pathClass.GetDirectoryName fileRecord[2])
                fileClass.Copy fileRecord[1] fileRecord[2] true
            )
        ) catch (
            local rollbackSucceeded = true
            for fileIndex in attemptedCount to 1 by -1 do (
                local fileRecord = copyPlan[fileIndex]
                try (
                    if (fileRecord[4]) then fileClass.Copy fileRecord[3] fileRecord[2] true else fileClass.Delete fileRecord[2]
                ) catch (rollbackSucceeded = false)
            )
            if (not rollbackSucceeded) do updateTask.keepStaging = true
            throw()
        )
        return destinationEntry
    ),

    fn onUpdateRestartTimerTick senderObject eventArgs = (
        senderObject.Stop()
        if (isClosing or isCancelRequested) do (
            try (dotNet.removeAllEventHandlers senderObject) catch()
            senderObject.Dispose()
            updateRestartTimer = undefined
            pendingRestartEntryPath = ""
            return false
        )
        -- Restart only after any import/drop has finished.
        if (isBusy) do (
            senderObject.Start()
            return true
        )
        local restartFilePath = pendingRestartEntryPath
        try (dotNet.removeAllEventHandlers senderObject) catch()
        senderObject.Dispose()
        updateRestartTimer = undefined
        pendingRestartEntryPath = ""
        try (
            if (restartFilePath == "" or not fileIsNonEmpty restartFilePath) do throw "Updated entry missing."
            fileIn restartFilePath
            return true
        ) catch (
            if (not isClosing) do addLog "Automatic restart failed. Run Dropper again." severityLevel: 3
            return false
        )
    ),

    fn scheduleUpdatedEntryRestart updatedEntryPath = (
        if (isClosing or isCancelRequested or updatedEntryPath == "" or not fileIsNonEmpty updatedEntryPath) do return false
        if (updateRestartTimer != undefined) do return false
        pendingRestartEntryPath = entryFilePath
        updateRestartTimer = dotNetObject "System.Windows.Forms.Timer"
        dotNet.setLifetimeControl updateRestartTimer #mxs
        updateRestartTimer.Interval = 350
        dotNet.addEventHandler updateRestartTimer "Tick" onUpdateRestartTimerTick
        updateRestartTimer.Start()
        return true
    ),

    fn completeUpdateJob updateTask = (
        if (updateTask.completionThreadId != uiThreadId) do throw "Update completion must run on the UI thread."
        if (isClosing or isCancelRequested or updateJob != updateTask or dropperApp != this) do return false
        updateJob = undefined
        if (mainForm == undefined or mainForm.IsDisposed) do return false
        if (not isInstalledPackageRuntime()) do return false
        if (updateTask.outcome == "ready") do (
            try (
                local installedEntryPath = installPreparedUpdate updateTask
                if (installedEntryPath != "") do (
                    addLog ("Update " + updateTask.latestVersion + " installed. Restarting Dropper.") severityLevel: 1
                    scheduleUpdatedEntryRestart installedEntryPath
                )
            ) catch (
                addLog (if updateTask.keepStaging then "Automatic update failed. Recovery files were kept in the update staging folder." else "Automatic update could not be installed; previous files were preserved.") severityLevel: 3
            )
        )
        if (updateTask.outcome == "error") do (
            addLog ("Automatic update failed (" + updateTask.failureStep + ").") severityLevel: 2
        )
        return true
    ),

    fn startAutomaticUpdateWorker = (
        if (isClosing or not isInstalledPackageRuntime() or updateJob != undefined) do return false
        try (
            dotNet.loadAssembly "System.IO.Compression.FileSystem"
            uiThreadId = (dotNetClass "System.Threading.Thread").CurrentThread.ManagedThreadId
            local jobId = createGuidString()
            local tempRoot = (dotNetClass "System.IO.Path").GetTempPath()
            updateJob = DropperUpdateJob ownerApp: this runtimeFolderPath: scriptFolderPath currentVersion: versionContent
            updateJob.downloadFilePath = (dotNetClass "System.IO.Path").Combine tempRoot ("Dropper-" + jobId + ".mzp")
            updateJob.stagingFolderPath = (dotNetClass "System.IO.Path").Combine tempRoot ("DropperUpdate-" + jobId)
            if (not updateJob.start()) do throw "Worker could not start."
            return true
        ) catch (
            updateJob = undefined
            addLog "Automatic update could not start." severityLevel: 2
            return false
        )
    ),

    fn onHelpFormClosed senderObject eventArgs = (
        helpForm = undefined
        return true
    ),

    fn showHelpForm = (
        if (helpForm != undefined) do (
            try (
                if (not helpForm.IsDisposed and helpForm.Visible) do (
                    helpForm.Activate()
                    return true
                )
                if (not helpForm.IsDisposed) do helpForm.Dispose()
            ) catch()
            helpForm = undefined
        )

        helpForm = dotNetObject "System.Windows.Forms.Form"
        helpForm.Text = "What Dropper can do"
        helpForm.FormBorderStyle = (dotNetClass "System.Windows.Forms.FormBorderStyle").FixedToolWindow
        helpForm.ClientSize = dotNetObject "System.Drawing.Size" 460 382
        helpForm.MaximizeBox = false
        helpForm.MinimizeBox = false
        helpForm.ShowInTaskbar = false
        helpForm.TopMost = true
        helpForm.StartPosition = (dotNetClass "System.Windows.Forms.FormStartPosition").CenterScreen
        applyFormTheme helpForm

        local helpTextBox = dotNetObject "System.Windows.Forms.RichTextBox"
        helpTextBox.Location = dotNetObject "System.Drawing.Point" 14 14
        helpTextBox.Size = dotNetObject "System.Drawing.Size" 432 294
        helpTextBox.ReadOnly = true
        helpTextBox.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        helpTextBox.BackColor = themeBackgroundColor()
        helpTextBox.ForeColor = themeTextColor()
        helpTextBox.ScrollBars = (dotNetClass "System.Windows.Forms.RichTextBoxScrollBars").Vertical
        helpTextBox.DetectUrls = false
        helpTextBox.TabStop = false
        helpTextBox.Rtf = "{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0 Segoe UI;}}\\fs18 \\b Drag and drop files or folders into Dropper\\b0\\par \\par \\b Archives (.zip, .rar, .7z)\\b0\\par \\tab - Unpacks the archive into a folder.\\par \\tab - Finds a suitable 3D model inside.\\par \\tab - Imports the model into the current scene.\\par \\tab - Relinks textures when possible.\\par \\tab - Opens protected archives with saved passwords, or asks once for all of them.\\par \\par \\b Folders\\b0\\par \\tab - Finds a suitable 3D model in the folder.\\par \\tab - Imports it and relinks textures from the folder.\\par \\tab - Leaves the folder and its files unchanged.\\par \\par \\b 3D models (.max, .fbx, .obj and others)\\b0\\par \\tab - Imports or merges the model.\\par \\tab - Places imported objects on the floor.\\par \\tab - Handles duplicate names safely.\\par \\tab - Reconnects nearby texture files.\\par \\par \\b Reference images\\b0\\par \\tab - Creates one image plane for each picture.\\par \\tab - Keeps the original image proportions.\\par \\tab - Places the pictures next to each other.\\par}"
        helpTextBox.SelectAll()
        helpTextBox.SelectionColor = themeTextColor()
        helpTextBox.Select 0 0
        helpForm.Controls.Add helpTextBox

        local helpGroundLink = dotNetObject "System.Windows.Forms.LinkLabel"
        helpGroundLink.Text = "3dground.net"
        helpGroundLink.Location = dotNetObject "System.Drawing.Point" 14 336
        helpGroundLink.Size = dotNetObject "System.Drawing.Size" 105 20
        applyLinkTheme helpGroundLink
        helpForm.Controls.Add helpGroundLink

        local helpMaxPkgLink = dotNetObject "System.Windows.Forms.LinkLabel"
        helpMaxPkgLink.Text = "maxpkg.dev"
        helpMaxPkgLink.Location = dotNetObject "System.Drawing.Point" 126 336
        helpMaxPkgLink.Size = dotNetObject "System.Drawing.Size" 100 20
        applyLinkTheme helpMaxPkgLink
        helpForm.Controls.Add helpMaxPkgLink

        local helpDonateButton = dotNetObject "System.Windows.Forms.Button"
        helpDonateButton.Text = "Donate"
        helpDonateButton.Location = dotNetObject "System.Drawing.Point" 336 328
        helpDonateButton.Size = dotNetObject "System.Drawing.Size" 110 34
        applyButtonTheme helpDonateButton accentButton:true
        helpForm.Controls.Add helpDonateButton

        dotNet.addEventHandler helpGroundLink "Click" onOpen3DGround
        dotNet.addEventHandler helpMaxPkgLink "Click" onOpenMaxPkg
        dotNet.addEventHandler helpDonateButton "Click" onDonate
        dotNet.addEventHandler helpForm "FormClosed" onHelpFormClosed
        dotNet.setLifetimeControl helpGroundLink #dotnet
        dotNet.setLifetimeControl helpMaxPkgLink #dotnet
        dotNet.setLifetimeControl helpDonateButton #dotnet
        helpForm.Show mainForm
        return true
    ),

    fn onHelpButtonClick senderObject eventArgs = (
        restartIdlePromotionTimer()
        return showHelpForm()
    ),

    fn saveSettingsFromControls = (
        if (settingsData == undefined or settingsExtractNextCheck == undefined) do return false
        settingsData.extractNextToArchive = settingsExtractNextCheck.Checked
        settingsData.customExtractFolder = settingsExtractFolderBox.Text
        settingsData.customRarExecutable = settingsRarExecutableBox.Text
        settingsData.showImporterDialogs = settingsImporterDialogsCheck.Checked
        settingsData.renameDuplicateNodes = settingsRenameNodesCheck.Checked
        settingsData.renameDuplicateMaterials = settingsRenameMaterialsCheck.Checked
        settingsData.createUniqueLayer = settingsUniqueLayerCheck.Checked
        settingsData.neverShowOrientationPanel = settingsOrientationPanelCheck.Checked
        if (not saveSettings()) do (
            messageBox ("Dropper could not save settings next to:\n" + entryFilePath) title:"Dropper"
            return false
        )
        return true
    ),

    fn onSettingsSameFolderChanged senderObject eventArgs = (
        restartIdlePromotionTimer()
        local areCustomFolderControlsEnabled = not settingsExtractNextCheck.Checked
        settingsExtractFolderBox.ReadOnly = not areCustomFolderControlsEnabled
        settingsExtractFolderBox.BackColor = if areCustomFolderControlsEnabled then themeInputColor() else themeSurfaceColor()
        settingsExtractBrowseButton.Enabled = areCustomFolderControlsEnabled
        return saveSettingsFromControls()
    ),

    fn onSettingsValueChanged senderObject eventArgs = (
        restartIdlePromotionTimer()
        return saveSettingsFromControls()
    ),

    fn onSettingsOrientationPanelChanged senderObject eventArgs = (
        restartIdlePromotionTimer()
        settingsData.neverShowOrientationPanel = settingsOrientationPanelCheck.Checked
        if (settingsData.neverShowOrientationPanel) then (
            if (orientationForm != undefined) do orientationForm.Close()
        ) else (
            if (orientationForm == undefined) do showOrientationForm()
        )
        return saveSettingsFromControls()
    ),

    fn onSettingsTextLeave senderObject eventArgs = (
        restartIdlePromotionTimer()
        return saveSettingsFromControls()
    ),

    fn chooseFolderWithExplorerDialog initialFolderPath = (
        local folderDialog = dotNetObject "System.Windows.Forms.OpenFileDialog"
        folderDialog.Title = "Choose the archive extraction folder"
        folderDialog.Filter = "Folders|*.folder"
        folderDialog.FileName = "Select this folder"
        folderDialog.AddExtension = false
        folderDialog.CheckFileExists = false
        folderDialog.CheckPathExists = true
        folderDialog.ValidateNames = false
        folderDialog.DereferenceLinks = true
        if (initialFolderPath != "" and (dotNetClass "System.IO.Directory").Exists initialFolderPath) do (
            folderDialog.InitialDirectory = initialFolderPath
        )
        if (folderDialog.ShowDialog settingsForm != (dotNetClass "System.Windows.Forms.DialogResult").OK) do return undefined

        local selectedFilePath = folderDialog.FileName
        if ((dotNetClass "System.IO.Directory").Exists selectedFilePath) do return selectedFilePath
        return (dotNetClass "System.IO.Path").GetDirectoryName selectedFilePath
    ),

    fn onSettingsBrowseExtract senderObject eventArgs = (
        restartIdlePromotionTimer()
        local selectedFolderPath = chooseFolderWithExplorerDialog settingsExtractFolderBox.Text
        if (selectedFolderPath != undefined and selectedFolderPath != "") do (
            settingsExtractFolderBox.Text = selectedFolderPath
            return saveSettingsFromControls()
        )
        return true
    ),

    fn onSettingsBrowseRar senderObject eventArgs = (
        restartIdlePromotionTimer()
        local fileDialog = dotNetObject "System.Windows.Forms.OpenFileDialog"
        fileDialog.Title = "Choose a RAR-compatible executable"
        fileDialog.Filter = "Executables|*.exe|All files|*.*"
        if (fileDialog.ShowDialog() == (dotNetClass "System.Windows.Forms.DialogResult").OK) do (
            settingsRarExecutableBox.Text = fileDialog.FileName
            return saveSettingsFromControls()
        )
        return true
    ),

    fn onSettingsFormClosed senderObject eventArgs = (
        settingsForm = undefined
        settingsPasswordList = undefined
        enableAccelerators = true
        return true
    ),

    -- The list shows only where each password fit last and when; the passwords themselves are never shown.
    fn refreshSavedPasswordList = (
        if (settingsPasswordList == undefined) do return false
        settingsPasswordList.Items.Clear()
        local savedPasswords = loadSavedPasswords()
        for savedPassword in savedPasswords do (
            local labelText = if (savedPassword.labelText != "") then savedPassword.labelText else "Archive password"
            settingsPasswordList.Items.Add (labelText + "   (" + savedPassword.dateText + ")")
            savedPassword.passwordText = ""
        )
        if (savedPasswords.count == 0) do settingsPasswordList.Items.Add "No saved passwords"
        settingsPasswordList.Enabled = (savedPasswords.count > 0)
        return true
    ),

    fn onSettingsDeletePassword senderObject eventArgs = (
        restartIdlePromotionTimer()
        if (settingsPasswordList == undefined or not settingsPasswordList.Enabled) do return false
        local selectedIndex = settingsPasswordList.SelectedIndex + 1
        if (selectedIndex < 1) do return false
        local savedPasswords = loadSavedPasswords()
        if (selectedIndex <= savedPasswords.count) do (
            deleteItem savedPasswords selectedIndex
            saveSavedPasswords savedPasswords
            addLog "A saved archive password was deleted."
        )
        for savedPassword in savedPasswords do savedPassword.passwordText = ""
        return refreshSavedPasswordList()
    ),

    fn onSettingsClearPasswords senderObject eventArgs = (
        restartIdlePromotionTimer()
        if (settingsPasswordList == undefined or not settingsPasswordList.Enabled) do return false
        local messageBoxClass = dotNetClass "System.Windows.Forms.MessageBox"
        local answer = messageBoxClass.Show settingsForm "Delete all saved archive passwords?" "Dropper" (dotNetClass "System.Windows.Forms.MessageBoxButtons").YesNo (dotNetClass "System.Windows.Forms.MessageBoxIcon").Question
        if (answer != (dotNetClass "System.Windows.Forms.DialogResult").Yes) do return false
        if (saveSavedPasswords #()) do addLog "All saved archive passwords were deleted."
        return refreshSavedPasswordList()
    ),

    fn addSettingsLabel parentControl captionContent xPosition yPosition controlWidth = (
        local labelControl = dotNetObject "System.Windows.Forms.Label"
        labelControl.Text = captionContent
        labelControl.Location = dotNetObject "System.Drawing.Point" xPosition yPosition
        labelControl.Size = dotNetObject "System.Drawing.Size" controlWidth 18
        labelControl.ForeColor = themeTextColor()
        parentControl.Controls.Add labelControl
        return labelControl
    ),

    fn showSettingsForm = (
        if (settingsForm != undefined) do (
            try (
                if (not settingsForm.IsDisposed and settingsForm.Visible) do (
                    settingsForm.Activate()
                    return true
                )
                if (not settingsForm.IsDisposed) do settingsForm.Dispose()
            ) catch()
            settingsForm = undefined
        )

        settingsForm = dotNetObject "System.Windows.Forms.Form"
        settingsForm.Text = "Dropper Settings"
        settingsForm.FormBorderStyle = (dotNetClass "System.Windows.Forms.FormBorderStyle").FixedToolWindow
        settingsForm.ClientSize = dotNetObject "System.Drawing.Size" 420 664
        settingsForm.MaximizeBox = false
        settingsForm.MinimizeBox = false
        settingsForm.ShowInTaskbar = false
        settingsForm.TopMost = true
        settingsForm.StartPosition = (dotNetClass "System.Windows.Forms.FormStartPosition").CenterScreen
        applyFormTheme settingsForm

        local archiveGroup = dotNetObject "System.Windows.Forms.GroupBox"
        archiveGroup.Text = "Archive extraction"
        archiveGroup.Location = dotNetObject "System.Drawing.Point" 10 10
        archiveGroup.Size = dotNetObject "System.Drawing.Size" 400 150
        applyGroupTheme archiveGroup
        settingsForm.Controls.Add archiveGroup

        settingsExtractNextCheck = dotNetObject "System.Windows.Forms.CheckBox"
        settingsExtractNextCheck.Text = "Extract next to archive"
        settingsExtractNextCheck.Location = dotNetObject "System.Drawing.Point" 12 22
        settingsExtractNextCheck.Size = dotNetObject "System.Drawing.Size" 260 24
        settingsExtractNextCheck.Checked = settingsData.extractNextToArchive
        applyCheckBoxTheme settingsExtractNextCheck
        archiveGroup.Controls.Add settingsExtractNextCheck

        addSettingsLabel archiveGroup "Custom extraction folder" 12 48 250
        local extractFolderBorder = dotNetObject "System.Windows.Forms.Panel"
        extractFolderBorder.Location = dotNetObject "System.Drawing.Point" 12 68
        extractFolderBorder.Size = dotNetObject "System.Drawing.Size" 330 24
        extractFolderBorder.BackColor = themeInputBorderColor()
        archiveGroup.Controls.Add extractFolderBorder
        settingsExtractFolderBox = dotNetObject "System.Windows.Forms.TextBox"
        settingsExtractFolderBox.Location = dotNetObject "System.Drawing.Point" 1 1
        settingsExtractFolderBox.Size = dotNetObject "System.Drawing.Size" 328 22
        settingsExtractFolderBox.Text = settingsData.customExtractFolder
        settingsExtractFolderBox.ReadOnly = settingsData.extractNextToArchive
        applyTextInputTheme settingsExtractFolderBox
        settingsExtractFolderBox.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        if (settingsExtractFolderBox.ReadOnly) do settingsExtractFolderBox.BackColor = themeSurfaceColor()
        extractFolderBorder.Controls.Add settingsExtractFolderBox

        settingsExtractBrowseButton = dotNetObject "System.Windows.Forms.Button"
        settingsExtractBrowseButton.Text = "..."
        settingsExtractBrowseButton.Location = dotNetObject "System.Drawing.Point" 348 68
        settingsExtractBrowseButton.Size = dotNetObject "System.Drawing.Size" 40 24
        settingsExtractBrowseButton.Enabled = not settingsData.extractNextToArchive
        applyButtonTheme settingsExtractBrowseButton
        archiveGroup.Controls.Add settingsExtractBrowseButton

        addSettingsLabel archiveGroup "RAR-compatible executable (optional)" 12 95 300
        local rarExecutableBorder = dotNetObject "System.Windows.Forms.Panel"
        rarExecutableBorder.Location = dotNetObject "System.Drawing.Point" 12 115
        rarExecutableBorder.Size = dotNetObject "System.Drawing.Size" 330 24
        rarExecutableBorder.BackColor = themeInputBorderColor()
        archiveGroup.Controls.Add rarExecutableBorder
        settingsRarExecutableBox = dotNetObject "System.Windows.Forms.TextBox"
        settingsRarExecutableBox.Location = dotNetObject "System.Drawing.Point" 1 1
        settingsRarExecutableBox.Size = dotNetObject "System.Drawing.Size" 328 22
        settingsRarExecutableBox.Text = settingsData.customRarExecutable
        applyTextInputTheme settingsRarExecutableBox
        settingsRarExecutableBox.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        rarExecutableBorder.Controls.Add settingsRarExecutableBox

        local browseRarButton = dotNetObject "System.Windows.Forms.Button"
        browseRarButton.Text = "..."
        browseRarButton.Location = dotNetObject "System.Drawing.Point" 348 115
        browseRarButton.Size = dotNetObject "System.Drawing.Size" 40 24
        applyButtonTheme browseRarButton
        archiveGroup.Controls.Add browseRarButton

        local importGroup = dotNetObject "System.Windows.Forms.GroupBox"
        importGroup.Text = "Import"
        importGroup.Location = dotNetObject "System.Drawing.Point" 10 168
        importGroup.Size = dotNetObject "System.Drawing.Size" 400 84
        applyGroupTheme importGroup
        settingsForm.Controls.Add importGroup

        settingsImporterDialogsCheck = dotNetObject "System.Windows.Forms.CheckBox"
        settingsImporterDialogsCheck.Text = "Show native importer dialogs"
        settingsImporterDialogsCheck.Location = dotNetObject "System.Drawing.Point" 12 22
        settingsImporterDialogsCheck.Size = dotNetObject "System.Drawing.Size" 300 24
        settingsImporterDialogsCheck.Checked = settingsData.showImporterDialogs
        applyCheckBoxTheme settingsImporterDialogsCheck
        importGroup.Controls.Add settingsImporterDialogsCheck

        settingsOrientationPanelCheck = dotNetObject "System.Windows.Forms.CheckBox"
        settingsOrientationPanelCheck.Text = "Never show Front / Left / Top panel"
        settingsOrientationPanelCheck.Location = dotNetObject "System.Drawing.Point" 12 48
        settingsOrientationPanelCheck.Size = dotNetObject "System.Drawing.Size" 320 24
        settingsOrientationPanelCheck.Checked = settingsData.neverShowOrientationPanel
        applyCheckBoxTheme settingsOrientationPanelCheck
        importGroup.Controls.Add settingsOrientationPanelCheck

        local safeMergeGroup = dotNetObject "System.Windows.Forms.GroupBox"
        safeMergeGroup.Text = "Safe merge"
        safeMergeGroup.Location = dotNetObject "System.Drawing.Point" 10 260
        safeMergeGroup.Size = dotNetObject "System.Drawing.Size" 400 102
        applyGroupTheme safeMergeGroup
        settingsForm.Controls.Add safeMergeGroup

        settingsRenameNodesCheck = dotNetObject "System.Windows.Forms.CheckBox"
        settingsRenameNodesCheck.Text = "Rename incoming duplicate nodes"
        settingsRenameNodesCheck.Location = dotNetObject "System.Drawing.Point" 12 20
        settingsRenameNodesCheck.Size = dotNetObject "System.Drawing.Size" 330 24
        settingsRenameNodesCheck.Checked = settingsData.renameDuplicateNodes
        applyCheckBoxTheme settingsRenameNodesCheck
        safeMergeGroup.Controls.Add settingsRenameNodesCheck

        settingsRenameMaterialsCheck = dotNetObject "System.Windows.Forms.CheckBox"
        settingsRenameMaterialsCheck.Text = "Rename incoming duplicate materials"
        settingsRenameMaterialsCheck.Location = dotNetObject "System.Drawing.Point" 12 46
        settingsRenameMaterialsCheck.Size = dotNetObject "System.Drawing.Size" 350 24
        settingsRenameMaterialsCheck.Checked = settingsData.renameDuplicateMaterials
        applyCheckBoxTheme settingsRenameMaterialsCheck
        safeMergeGroup.Controls.Add settingsRenameMaterialsCheck

        settingsUniqueLayerCheck = dotNetObject "System.Windows.Forms.CheckBox"
        settingsUniqueLayerCheck.Text = "Create a unique import layer"
        settingsUniqueLayerCheck.Location = dotNetObject "System.Drawing.Point" 12 72
        settingsUniqueLayerCheck.Size = dotNetObject "System.Drawing.Size" 300 24
        settingsUniqueLayerCheck.Checked = settingsData.createUniqueLayer
        applyCheckBoxTheme settingsUniqueLayerCheck
        safeMergeGroup.Controls.Add settingsUniqueLayerCheck

        local passwordGroup = dotNetObject "System.Windows.Forms.GroupBox"
        passwordGroup.Text = "Saved archive passwords"
        passwordGroup.Location = dotNetObject "System.Drawing.Point" 10 370
        passwordGroup.Size = dotNetObject "System.Drawing.Size" 400 124
        applyGroupTheme passwordGroup
        settingsForm.Controls.Add passwordGroup

        settingsPasswordList = dotNetObject "System.Windows.Forms.ListBox"
        settingsPasswordList.Location = dotNetObject "System.Drawing.Point" 12 22
        settingsPasswordList.Size = dotNetObject "System.Drawing.Size" 376 62
        settingsPasswordList.IntegralHeight = false
        settingsPasswordList.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").FixedSingle
        settingsPasswordList.BackColor = themeInputColor()
        settingsPasswordList.ForeColor = themeTextColor()
        passwordGroup.Controls.Add settingsPasswordList
        refreshSavedPasswordList()

        local deletePasswordButton = dotNetObject "System.Windows.Forms.Button"
        deletePasswordButton.Text = "Delete"
        deletePasswordButton.Location = dotNetObject "System.Drawing.Point" 12 90
        deletePasswordButton.Size = dotNetObject "System.Drawing.Size" 84 26
        applyButtonTheme deletePasswordButton
        passwordGroup.Controls.Add deletePasswordButton

        local clearPasswordsButton = dotNetObject "System.Windows.Forms.Button"
        clearPasswordsButton.Text = "Clear all"
        clearPasswordsButton.Location = dotNetObject "System.Drawing.Point" 102 90
        clearPasswordsButton.Size = dotNetObject "System.Drawing.Size" 84 26
        applyButtonTheme clearPasswordsButton
        passwordGroup.Controls.Add clearPasswordsButton

        local passwordNoteLabel = addSettingsLabel passwordGroup "Encrypted by Windows" 196 95 190
        passwordNoteLabel.ForeColor = themeMutedTextColor()

        local aboutGroup = dotNetObject "System.Windows.Forms.GroupBox"
        aboutGroup.Text = "About"
        aboutGroup.Location = dotNetObject "System.Drawing.Point" 10 502
        aboutGroup.Size = dotNetObject "System.Drawing.Size" 400 152
        applyGroupTheme aboutGroup
        settingsForm.Controls.Add aboutGroup

        local productLabel = addSettingsLabel aboutGroup "Dropper" 12 22 190
        productLabel.Font = dotNetObject "System.Drawing.Font" productLabel.Font (dotNetClass "System.Drawing.FontStyle").Bold
        addSettingsLabel aboutGroup "Lukianenko Vasyl" 12 48 190
        addSettingsLabel aboutGroup versionContent 12 72 190

        local groundLink = dotNetObject "System.Windows.Forms.LinkLabel"
        groundLink.Text = "3dground.net"
        groundLink.Location = dotNetObject "System.Drawing.Point" 220 24
        groundLink.Size = dotNetObject "System.Drawing.Size" 165 20
        applyLinkTheme groundLink
        aboutGroup.Controls.Add groundLink

        local maxPkgLink = dotNetObject "System.Windows.Forms.LinkLabel"
        maxPkgLink.Text = "maxpkg.dev"
        maxPkgLink.Location = dotNetObject "System.Drawing.Point" 220 50
        maxPkgLink.Size = dotNetObject "System.Drawing.Size" 165 20
        applyLinkTheme maxPkgLink
        aboutGroup.Controls.Add maxPkgLink

        local donateButton = dotNetObject "System.Windows.Forms.Button"
        donateButton.Text = "Donate"
        donateButton.Location = dotNetObject "System.Drawing.Point" 278 96
        donateButton.Size = dotNetObject "System.Drawing.Size" 110 34
        applyButtonTheme donateButton accentButton:true
        aboutGroup.Controls.Add donateButton

        dotNet.addEventHandler settingsExtractNextCheck "CheckedChanged" onSettingsSameFolderChanged
        dotNet.addEventHandler settingsExtractNextCheck "CheckedChanged" onThemedCheckStateChanged
        dotNet.addEventHandler settingsExtractFolderBox "Leave" onSettingsTextLeave
        dotNet.addEventHandler settingsRarExecutableBox "Leave" onSettingsTextLeave
        dotNet.addEventHandler settingsImporterDialogsCheck "CheckedChanged" onSettingsValueChanged
        dotNet.addEventHandler settingsImporterDialogsCheck "CheckedChanged" onThemedCheckStateChanged
        dotNet.addEventHandler settingsOrientationPanelCheck "CheckedChanged" onSettingsOrientationPanelChanged
        dotNet.addEventHandler settingsOrientationPanelCheck "CheckedChanged" onThemedCheckStateChanged
        dotNet.addEventHandler settingsRenameNodesCheck "CheckedChanged" onSettingsValueChanged
        dotNet.addEventHandler settingsRenameNodesCheck "CheckedChanged" onThemedCheckStateChanged
        dotNet.addEventHandler settingsRenameMaterialsCheck "CheckedChanged" onSettingsValueChanged
        dotNet.addEventHandler settingsRenameMaterialsCheck "CheckedChanged" onThemedCheckStateChanged
        dotNet.addEventHandler settingsUniqueLayerCheck "CheckedChanged" onSettingsValueChanged
        dotNet.addEventHandler settingsUniqueLayerCheck "CheckedChanged" onThemedCheckStateChanged
        dotNet.addEventHandler settingsExtractBrowseButton "Click" onSettingsBrowseExtract
        dotNet.addEventHandler browseRarButton "Click" onSettingsBrowseRar
        dotNet.addEventHandler groundLink "Click" onOpen3DGround
        dotNet.addEventHandler maxPkgLink "Click" onOpenMaxPkg
        dotNet.addEventHandler donateButton "Click" onDonate
        dotNet.addEventHandler deletePasswordButton "Click" onSettingsDeletePassword
        dotNet.addEventHandler clearPasswordsButton "Click" onSettingsClearPasswords
        dotNet.addEventHandler settingsForm "FormClosed" onSettingsFormClosed
        dotNet.setLifetimeControl browseRarButton #dotnet
        dotNet.setLifetimeControl groundLink #dotnet
        dotNet.setLifetimeControl maxPkgLink #dotnet
        dotNet.setLifetimeControl donateButton #dotnet
        dotNet.setLifetimeControl deletePasswordButton #dotnet
        dotNet.setLifetimeControl clearPasswordsButton #dotnet

        enableAccelerators = false
        settingsForm.Show mainForm
        return true
    ),

    fn onSettingsButtonClick senderObject eventArgs = (
        restartIdlePromotionTimer()
        return showSettingsForm()
    ),

    fn compareFilePaths firstFilePath secondFilePath = (
        local firstLowerPath = toLower (firstFilePath as string)
        local secondLowerPath = toLower (secondFilePath as string)
        if (firstLowerPath < secondLowerPath) do return -1
        if (firstLowerPath > secondLowerPath) do return 1
        return 0
    ),

    fn isArchiveExtension fileExtension = (
        return ((findItem #(".zip", ".rar", ".7z") fileExtension) > 0)
    ),

    fn isModelExtension fileExtension = (
        return ((findItem #(".max", ".fbx", ".obj", ".3ds", ".iges", ".igs", ".skp", ".dwg", ".dae", ".stl", ".abc", ".dxf") fileExtension) > 0)
    ),

    fn isReadableBitmap filePath = (
        local bitmapInfoData = undefined
        try (bitmapInfoData = getBitmapInfo filePath) catch (bitmapInfoData = undefined)
        return (bitmapInfoData != undefined)
    ),

    fn isReparsePointFolder folderPath = (
        local attributeNumber = 0
        try (attributeNumber = ((dotNetClass "System.IO.File").GetAttributes folderPath).value__) catch (return true)
        return ((bit.and attributeNumber 1024) != 0)
    ),

    -- Walks a folder tree without following junctions and skips subfolders that cannot be read,
    -- so a dropped user folder never stops the search with an access error.
    fn collectFilesSafely rootFolderPath searchPattern = (
        local foundFilePaths = #()
        local directoryClass = dotNetClass "System.IO.Directory"
        local pendingFolders = #(rootFolderPath)
        while (pendingFolders.count > 0) do (
            local currentFolderPath = pendingFolders[pendingFolders.count]
            deleteItem pendingFolders pendingFolders.count
            try (join foundFilePaths (directoryClass.GetFiles currentFolderPath searchPattern)) catch()
            local childFolderPaths = #()
            try (childFolderPaths = directoryClass.GetDirectories currentFolderPath) catch (childFolderPaths = #())
            for childFolderPath in childFolderPaths where (not isReparsePointFolder childFolderPath) do append pendingFolders childFolderPath
        )
        return foundFilePaths
    ),

    fn findFilesByExtensions rootFolderPath extensionArray = (
        local foundFilePaths = #()
        for fileExtension in extensionArray do (
            local matchedFilePaths = collectFilesSafely rootFolderPath ("*" + fileExtension)
            -- .NET also matches longer extensions for 3-letter patterns (*.max finds *.max_bak); keep exact ones only.
            for matchedFilePath in matchedFilePaths where (toLower ((dotNetClass "System.IO.Path").GetExtension matchedFilePath)) == fileExtension do append foundFilePaths matchedFilePath
        )
        qsort foundFilePaths compareFilePaths
        return foundFilePaths
    ),

    fn makeRelativeFilePath rootFolderPath sourceFilePath = (
        local normalizedRoot = normalizeFolderPath ((dotNetClass "System.IO.Path").GetFullPath rootFolderPath)
        local normalizedSource = (dotNetClass "System.IO.Path").GetFullPath sourceFilePath
        if (findString (toLower normalizedSource) (toLower normalizedRoot) == 1) do return (substring normalizedSource (normalizedRoot.count + 1) -1)
        return normalizedSource
    ),

    fn getRendererTagFromFile filePath = (
        local baseFileName = toLower ((dotNetClass "System.IO.Path").GetFileNameWithoutExtension filePath)
        local normalizedFileName = substituteString (substituteString baseFileName "-" "_") "." "_"
        local fileTokens = filterString normalizedFileName "_ "
        if (findString baseFileName "corona" != undefined or findString baseFileName "coron" != undefined or (findItem fileTokens "crn") > 0) do return "corona"
        if (findString baseFileName "vray" != undefined or findString baseFileName "v-ray" != undefined or findString baseFileName "v_ray" != undefined or (findItem fileTokens "vr") > 0) do return "vray"
        return "other"
    ),

    fn getCurrentRendererTag = (
        local rendererClassName = toLower ((classOf renderers.current) as string)
        if (findString rendererClassName "corona" != undefined) do return "corona"
        if (findString rendererClassName "vray" != undefined or findString rendererClassName "v_ray" != undefined) do return "vray"
        return "other"
    ),

    fn get3dsMaxYearFromFormatVersion formatVersion = (
        local versionYear = 2000 + (((formatVersion as integer) / 1000) - 2)
        return versionYear as integer
    ),

    fn inspectMaxCandidate maxFilePath rootFolderPath = (
        local candidateData = DropperSceneCandidateData sourceFilePath:maxFilePath relativeFilePath:(makeRelativeFilePath rootFolderPath maxFilePath) fileExtension:".max" rendererTag:(getRendererTagFromFile maxFilePath)
        if (not isMaxFile maxFilePath) do (
            candidateData.isCompatible = false
            candidateData.errorMessage = "Invalid MAX file"
            return candidateData
        )
        local versionData = undefined
        try (versionData = getMaxFileVersionData maxFilePath) catch (versionData = undefined)
        if (versionData != undefined and versionData.count > 0) do (
            candidateData.versionLabel = "3ds Max " + ((get3dsMaxYearFromFormatVersion versionData[1]) as string)
            if (versionData[1] > (maxVersion())[1]) do (
                candidateData.isCompatible = false
                candidateData.errorMessage = "Saved by a newer MAX file format"
                return candidateData
            )
        )
        local missingDllNames = #()
        local objectNames = undefined
        try (objectNames = getMAXFileObjectNames maxFilePath quiet:true missingDLLsList:&missingDllNames) catch (
            try (objectNames = getMAXFileObjectNames maxFilePath quiet:true) catch (objectNames = undefined)
        )
        if (objectNames == undefined) do candidateData.warningMessage = "Scene preview was unavailable"
        if (missingDllNames != undefined and missingDllNames.count > 0) do candidateData.warningMessage = (missingDllNames.count as string) + " missing plug-in DLL(s)"
        return candidateData
    ),

    fn chooseSceneCandidate candidateArray dialogTitle = (
        if (candidateArray.count == 0) do return undefined
        if (candidateArray.count == 1) do return candidateArray[1]
        local chooserForm = dotNetObject "System.Windows.Forms.Form"
        chooserForm.Text = dialogTitle
        chooserForm.FormBorderStyle = (dotNetClass "System.Windows.Forms.FormBorderStyle").FixedToolWindow
        chooserForm.ClientSize = dotNetObject "System.Drawing.Size" 460 320
        chooserForm.StartPosition = (dotNetClass "System.Windows.Forms.FormStartPosition").CenterParent
        chooserForm.ShowInTaskbar = false
        chooserForm.TopMost = true
        applyFormTheme chooserForm
        local candidateListBorderPanel = dotNetObject "System.Windows.Forms.Panel"
        candidateListBorderPanel.Location = dotNetObject "System.Drawing.Point" 10 10
        candidateListBorderPanel.Size = dotNetObject "System.Drawing.Size" 440 260
        candidateListBorderPanel.BackColor = themeInputBorderColor()
        chooserForm.Controls.Add candidateListBorderPanel
        local candidateListBox = dotNetObject "System.Windows.Forms.ListBox"
        candidateListBox.Location = dotNetObject "System.Drawing.Point" 1 1
        candidateListBox.Size = dotNetObject "System.Drawing.Size" 438 258
        candidateListBox.BackColor = themeInputColor()
        candidateListBox.ForeColor = themeTextColor()
        candidateListBox.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        candidateListBox.IntegralHeight = false
        candidateListBox.HorizontalScrollbar = true
        for candidateData in candidateArray do (
            local displayContent = (dotNetClass "System.IO.Path").GetFileName candidateData.sourceFilePath
            displayContent += " | " + candidateData.rendererTag
            if (candidateData.versionLabel != "") do displayContent += " | " + candidateData.versionLabel
            if (candidateData.warningMessage != "") do displayContent += " | WARNING: " + candidateData.warningMessage
            candidateListBox.Items.Add displayContent
        )
        candidateListBox.SelectedIndex = 0
        candidateListBorderPanel.Controls.Add candidateListBox
        local useButton = dotNetObject "System.Windows.Forms.Button"
        useButton.Text = "Use Selected"
        useButton.Location = dotNetObject "System.Drawing.Point" 230 280
        useButton.Size = dotNetObject "System.Drawing.Size" 130 28
        useButton.DialogResult = (dotNetClass "System.Windows.Forms.DialogResult").OK
        applyButtonTheme useButton accentButton:true
        chooserForm.Controls.Add useButton
        local cancelButton = dotNetObject "System.Windows.Forms.Button"
        cancelButton.Text = "Cancel"
        cancelButton.Location = dotNetObject "System.Drawing.Point" 370 280
        cancelButton.Size = dotNetObject "System.Drawing.Size" 80 28
        cancelButton.DialogResult = (dotNetClass "System.Windows.Forms.DialogResult").Cancel
        applyButtonTheme cancelButton
        chooserForm.Controls.Add cancelButton
        chooserForm.AcceptButton = useButton
        chooserForm.CancelButton = cancelButton
        local dialogResult = chooserForm.ShowDialog mainForm
        local selectedIndex = candidateListBox.SelectedIndex
        chooserForm.Dispose()
        if (dialogResult != (dotNetClass "System.Windows.Forms.DialogResult").OK or selectedIndex < 0) do return undefined
        return candidateArray[selectedIndex + 1]
    ),

    fn selectMaxCandidate rootFolderPath = (
        local maxFilePaths = findFilesByExtensions rootFolderPath #(".max")
        local compatibleCandidates = #()
        for maxFilePath in maxFilePaths do (
            local candidateData = inspectMaxCandidate maxFilePath rootFolderPath
            if (candidateData.isCompatible) then (
                append compatibleCandidates candidateData
                if (candidateData.warningMessage != "") do addLog (candidateData.relativeFilePath + ": " + candidateData.warningMessage) severityLevel:2
            ) else (
                addLog (candidateData.relativeFilePath + ": " + candidateData.errorMessage) severityLevel:2
            )
        )
        if (compatibleCandidates.count == 0) do return undefined
        if (compatibleCandidates.count == 1) do return compatibleCandidates[1]
        local rendererTag = getCurrentRendererTag()
        local rendererMatches = for candidateData in compatibleCandidates where candidateData.rendererTag == rendererTag collect candidateData
        if (rendererMatches.count == 1) do return rendererMatches[1]
        if (rendererMatches.count > 1) do return chooseSceneCandidate rendererMatches "Choose MAX file"
        return chooseSceneCandidate compatibleCandidates "Choose MAX file"
    ),

    fn selectFallbackCandidate rootFolderPath = (
        local extensionGroups = #(#(".fbx"), #(".obj"), #(".3ds"), #(".iges", ".igs"), #(".skp"), #(".dwg"), #(".dae"), #(".stl"), #(".abc"), #(".dxf"))
        for extensionGroup in extensionGroups do (
            local candidateFilePaths = findFilesByExtensions rootFolderPath extensionGroup
            if (candidateFilePaths.count > 0) do (
                local candidateArray = for candidateFilePath in candidateFilePaths collect (
                    DropperSceneCandidateData sourceFilePath:candidateFilePath relativeFilePath:(makeRelativeFilePath rootFolderPath candidateFilePath) fileExtension:(toLower ((dotNetClass "System.IO.Path").GetExtension candidateFilePath))
                )
                return chooseSceneCandidate candidateArray "Choose model file"
            )
        )
        return undefined
    ),

    fn collectSceneNodeHandles = (
        local nodeHandles = #()
        for sceneNode in objects do append nodeHandles sceneNode.handle
        return nodeHandles
    ),

    fn collectNewSceneNodes handlesBefore = (
        local newSceneNodes = #()
        for sceneNode in objects where (findItem handlesBefore sceneNode.handle) == 0 do append newSceneNodes sceneNode
        return newSceneNodes
    ),

    fn performSafeMerge maxFilePath = (
        local isSuccessful = false
        setStatus ("Merging " + (dotNetClass "System.IO.Path").GetFileName maxFilePath)
        boost()
        try (
            if (settingsData.renameDuplicateNodes and settingsData.renameDuplicateMaterials) then (
                isSuccessful = mergeMAXFile maxFilePath #select #noRedraw #autoRenameDups #renameMtlDups #neverReparent quiet:true
            ) else if (settingsData.renameDuplicateNodes and not settingsData.renameDuplicateMaterials) then (
                isSuccessful = mergeMAXFile maxFilePath #select #noRedraw #autoRenameDups #useSceneMtlDups #neverReparent quiet:true
            ) else if (not settingsData.renameDuplicateNodes and settingsData.renameDuplicateMaterials) then (
                isSuccessful = mergeMAXFile maxFilePath #select #noRedraw #skipDups #renameMtlDups #neverReparent quiet:true
            ) else (
                isSuccessful = mergeMAXFile maxFilePath #select #noRedraw #skipDups #useSceneMtlDups #neverReparent quiet:true
            )
        ) catch (
            addLog ("MAX merge failed: " + (getCurrentException() as string)) severityLevel:3
            isSuccessful = false
        )
        return isSuccessful
    ),

    fn performModelImport modelFilePath = (
        local isSuccessful = false
        setStatus ("Importing " + (dotNetClass "System.IO.Path").GetFileName modelFilePath)
        boost()
        try (
            if (settingsData.showImporterDialogs) then (isSuccessful = importFile modelFilePath) else (isSuccessful = importFile modelFilePath #noPrompt)
        ) catch (
            addLog ("Model import failed: " + (getCurrentException() as string)) severityLevel:3
            isSuccessful = false
        )
        return isSuccessful
    ),

    fn getRootNodes sceneNodeArray = (
        local rootNodes = #()
        for sceneNode in sceneNodeArray do (
            if (sceneNode.parent == undefined or (findItem sceneNodeArray sceneNode.parent) == 0) do append rootNodes sceneNode
        )
        return rootNodes
    ),

    fn groundNewNodes sceneNodeArray = (
        if (sceneNodeArray.count == 0) do return false
        local geometryNodes = for sceneNode in sceneNodeArray where (superClassOf sceneNode == GeometryClass) collect sceneNode
        local boundingNodes = if geometryNodes.count > 0 then geometryNodes else sceneNodeArray
        local minimumZ = 1e30
        local hasBounds = false
        for sceneNode in boundingNodes do (
            try (
                local nodeBounds = nodeGetBoundingBox sceneNode (matrix3 1)
                minimumZ = amin minimumZ nodeBounds[1].z nodeBounds[2].z
                hasBounds = true
            ) catch()
        )
        if (not hasBounds) do return false
        local zOffset = -minimumZ
        for rootNode in (getRootNodes sceneNodeArray) do try (rootNode.pos.z += zOffset) catch()
        return true
    ),

    fn getSceneNodeBounds sceneNodeArray = (
        if (sceneNodeArray.count == 0) do return undefined
        local minimumBounds = [1e30, 1e30, 1e30]
        local maximumBounds = [-1e30, -1e30, -1e30]
        local hasBounds = false
        for sceneNode in sceneNodeArray do (
            try (
                local nodeBounds = nodeGetBoundingBox sceneNode (matrix3 1)
                minimumBounds.x = amin minimumBounds.x nodeBounds[1].x nodeBounds[2].x
                minimumBounds.y = amin minimumBounds.y nodeBounds[1].y nodeBounds[2].y
                minimumBounds.z = amin minimumBounds.z nodeBounds[1].z nodeBounds[2].z
                maximumBounds.x = amax maximumBounds.x nodeBounds[1].x nodeBounds[2].x
                maximumBounds.y = amax maximumBounds.y nodeBounds[1].y nodeBounds[2].y
                maximumBounds.z = amax maximumBounds.z nodeBounds[1].z nodeBounds[2].z
                hasBounds = true
            ) catch()
        )
        if (not hasBounds) do return undefined
        return #(minimumBounds, maximumBounds)
    ),

    fn placeSceneNodeGroup sceneNodeArray placementData = (
        if (placementData == undefined or sceneNodeArray.count == 0) do return false
        local groupBounds = getSceneNodeBounds sceneNodeArray
        if (groupBounds == undefined) do return false
        local groupWidth = groupBounds[2].x - groupBounds[1].x
        local spacingSize = amax ((units.decodeValue "0.1m")) (groupWidth * 0.1)
        if (placementData.hasPlacedGroup) do (
            local xOffset = placementData.nextX - groupBounds[1].x
            for rootNode in (getRootNodes sceneNodeArray) do try (rootNode.pos.x += xOffset) catch()
            groupBounds[1].x += xOffset
            groupBounds[2].x += xOffset
        )
        placementData.nextX = groupBounds[2].x + spacingSize
        placementData.hasPlacedGroup = true
        return true
    ),

    fn makeUniqueLayerName sourceFilePath = (
        local sourceName = ""
        if ((dotNetClass "System.IO.Directory").Exists sourceFilePath) then (
            local trimmedFolderPath = trimRight (substituteString (sourceFilePath as string) "/" "\\") "\\"
            sourceName = (dotNetClass "System.IO.Path").GetFileName trimmedFolderPath
        ) else (
            sourceName = (dotNetClass "System.IO.Path").GetFileNameWithoutExtension sourceFilePath
        )
        local baseLayerName = "DROP_" + sourceName
        baseLayerName = substituteString (substituteString baseLayerName ":" "_") "/" "_"
        local candidateLayerName = baseLayerName
        local suffixNumber = 2
        while (LayerManager.getLayerFromName candidateLayerName != undefined) do (
            candidateLayerName = baseLayerName + "_" + formattedPrint suffixNumber format:"03d"
            suffixNumber += 1
        )
        return candidateLayerName
    ),

    fn assignNodesToUniqueLayer sceneNodeArray sourceFilePath = (
        if (not settingsData.createUniqueLayer or sceneNodeArray.count == 0) do return false
        local destinationLayer = LayerManager.newLayerFromName (makeUniqueLayerName sourceFilePath)
        if (destinationLayer == undefined) do return false
        for sceneNode in sceneNodeArray do try (destinationLayer.addNode sceneNode) catch()
        return true
    ),

    fn getMapClassArray = (
        local mapClasses = #(Bitmaptexture)
        local optionalClass = undefined
        try (optionalClass = CoronaBitmap) catch (optionalClass = undefined)
        if (optionalClass != undefined) do appendIfUnique mapClasses optionalClass
        try (optionalClass = VRayBitmap) catch (optionalClass = undefined)
        if (optionalClass != undefined) do appendIfUnique mapClasses optionalClass
        try (optionalClass = VRayHDRI) catch (optionalClass = undefined)
        if (optionalClass != undefined) do appendIfUnique mapClasses optionalClass
        return mapClasses
    ),

    fn getTextureMapsForNodes sceneNodeArray = (
        local textureMaps = #()
        for sceneNode in sceneNodeArray do (
            for mapClass in (getMapClassArray()) do (
                local nodeMaps = #()
                try (nodeMaps = getClassInstances mapClass target:sceneNode processChildren:true) catch (nodeMaps = #())
                for textureMap in nodeMaps do appendIfUnique textureMaps textureMap
            )
        )
        return textureMaps
    ),

    fn countCommonTrailingSegments firstFilePath secondFilePath = (
        local firstSegments = filterString (toLower (substituteString firstFilePath "/" "\\")) "\\"
        local secondSegments = filterString (toLower (substituteString secondFilePath "/" "\\")) "\\"
        local firstIndex = firstSegments.count
        local secondIndex = secondSegments.count
        local matchingCount = 0
        while (firstIndex > 0 and secondIndex > 0 and firstSegments[firstIndex] == secondSegments[secondIndex]) do (
            matchingCount += 1
            firstIndex -= 1
            secondIndex -= 1
        )
        return matchingCount
    ),

    fn resolveTextureFile originalFilePath indexedFilePaths = (
        local originalFileName = toLower ((dotNetClass "System.IO.Path").GetFileName originalFilePath)
        local fileMatches = for indexedFilePath in indexedFilePaths where (toLower ((dotNetClass "System.IO.Path").GetFileName indexedFilePath)) == originalFileName collect indexedFilePath
        if (fileMatches.count == 0) do return #(#missing, "", #())
        if (fileMatches.count == 1) do return #(#found, fileMatches[1], fileMatches)
        local bestScore = -1
        local bestMatches = #()
        for matchedFilePath in fileMatches do (
            local matchScore = countCommonTrailingSegments originalFilePath matchedFilePath
            if (matchScore > bestScore) then (
                bestScore = matchScore
                bestMatches = #(matchedFilePath)
            ) else if (matchScore == bestScore) do append bestMatches matchedFilePath
        )
        if (bestMatches.count == 1) do return #(#found, bestMatches[1], fileMatches)
        return #(#ambiguous, "", bestMatches)
    ),

    fn textureMapIsSharedWithOldNode textureMap sceneNodeArray = (
        local dependentNodes = #()
        try (dependentNodes = refs.dependentNodes textureMap) catch (dependentNodes = #())
        for dependentNode in dependentNodes where (findItem sceneNodeArray dependentNode) == 0 do return true
        return false
    ),

    fn getTextureMapFilePath textureMap = (
        if (textureMap == undefined) do return ""
        local filePropertyNames = #(#filename, #file, #HDRIMapName)
        for filePropertyName in filePropertyNames do (
            if (isProperty textureMap filePropertyName) do (
                local filePathContent = ""
                try (filePathContent = getProperty textureMap filePropertyName) catch (filePathContent = "")
                if (filePathContent != undefined and filePathContent != "") do return (filePathContent as string)
            )
        )
        return ""
    ),

    fn setTextureMapFilePath textureMap filePathContent = (
        if (textureMap == undefined or filePathContent == undefined or filePathContent == "") do return false
        local filePropertyNames = #(#filename, #file, #HDRIMapName)
        for filePropertyName in filePropertyNames do (
            if (isProperty textureMap filePropertyName) do (
                try (
                    setProperty textureMap filePropertyName filePathContent
                    return true
                ) catch()
            )
        )
        return false
    ),

    fn relinkTextures sceneNodeArray searchFolderPath = (
        local relinkData = DropperRelinkResultData()
        if (sceneNodeArray.count == 0 or searchFolderPath == "" or not (dotNetClass "System.IO.Directory").Exists searchFolderPath) do return relinkData
        local indexedFilePaths = collectFilesSafely searchFolderPath "*"
        local textureMaps = getTextureMapsForNodes sceneNodeArray
        for textureMap in textureMaps do (
            local originalFilePath = ""
            try (originalFilePath = getTextureMapFilePath textureMap) catch (originalFilePath = "")
            if (originalFilePath != undefined and originalFilePath != "") do (
                if ((dotNetClass "System.IO.File").Exists originalFilePath) then (
                    relinkData.availableCount += 1
                ) else if (textureMapIsSharedWithOldNode textureMap sceneNodeArray) then (
                    relinkData.sharedCount += 1
                    addLog ("Skipped a texture shared with the existing scene: " + originalFilePath) severityLevel:2
                ) else (
                    local resolutionData = resolveTextureFile originalFilePath indexedFilePaths
                    if (resolutionData[1] == #found) then (
                        local isRelinked = false
                        try (isRelinked = setTextureMapFilePath textureMap resolutionData[2]) catch (isRelinked = false)
                        if (isRelinked) then (
                            relinkData.relinkedCount += 1
                            addLog ("Relinked texture: " + originalFilePath + " -> " + resolutionData[2]) severityLevel:1
                        ) else (
                            relinkData.missingCount += 1
                            addLog ("Could not assign texture: " + originalFilePath) severityLevel:3
                        )
                    ) else if (resolutionData[1] == #ambiguous) then (
                        relinkData.ambiguousCount += 1
                        addLog ("Ambiguous texture: " + originalFilePath + " | candidates: " + (resolutionData[3] as string)) severityLevel:2
                    ) else (
                        relinkData.missingCount += 1
                        addLog ("Missing texture: " + originalFilePath) severityLevel:2
                    )
                )
            )
        )
        addLog ("Textures - available: " + (relinkData.availableCount as string) + ", relinked: " + (relinkData.relinkedCount as string) + ", ambiguous: " + (relinkData.ambiguousCount as string) + ", missing: " + (relinkData.missingCount as string) + ", shared: " + (relinkData.sharedCount as string))
        return relinkData
    ),

    fn postProcessImportedNodes sceneNodeArray sourceFilePath searchFolderPath placementData:undefined = (
        if (sceneNodeArray.count == 0) do return false
        if (not groundNewNodes sceneNodeArray) do addLog "Could not calculate model bounds; Z position was preserved." severityLevel:2
        if (placementData != undefined and not (placeSceneNodeGroup sceneNodeArray placementData)) do addLog "Could not calculate model bounds; horizontal placement was preserved." severityLevel:2
        assignNodesToUniqueLayer sceneNodeArray sourceFilePath
        relinkTextures sceneNodeArray searchFolderPath
        try (select sceneNodeArray; max tool zoomextents all) catch (addLog "Viewport zoom could not be completed." severityLevel:2)
        redrawViews()
        return true
    ),

    fn processModelCandidate candidateData searchFolderPath layerSourceFilePath:undefined placementData:undefined = (
        if (candidateData == undefined) do return false
        local effectiveLayerSourceFilePath = if layerSourceFilePath == undefined then candidateData.sourceFilePath else layerSourceFilePath
        local handlesBefore = collectSceneNodeHandles()
        local isSuccessful = false
        if (candidateData.fileExtension == ".max") then (
            local currentRendererTag = getCurrentRendererTag()
            if (candidateData.rendererTag != "other" and currentRendererTag != "other" and candidateData.rendererTag != currentRendererTag) do addLog ("Renderer mismatch accepted: scene is " + currentRendererTag + ", file is " + candidateData.rendererTag + ".")
            isSuccessful = performSafeMerge candidateData.sourceFilePath
        ) else (
            isSuccessful = performModelImport candidateData.sourceFilePath
        )
        local newSceneNodes = collectNewSceneNodes handlesBefore
        if (not isSuccessful or newSceneNodes.count == 0) do (
            if (newSceneNodes.count > 0) do try (delete newSceneNodes) catch()
            return false
        )
        postProcessImportedNodes newSceneNodes effectiveLayerSourceFilePath searchFolderPath placementData:placementData
        addLog ("Imported " + (newSceneNodes.count as string) + " node(s) from: " + candidateData.sourceFilePath) severityLevel:1
        return true
    ),

    fn createMaterialForRenderer = (
        local rendererTag = getCurrentRendererTag()
        local materialInstance = undefined
        local materialClass = undefined
        if (rendererTag == "corona") do (
            try (materialClass = CoronaPhysicalMtl) catch (materialClass = undefined)
            if (materialClass == undefined) do try (materialClass = CoronaLegacyMtl) catch (materialClass = undefined)
            if (materialClass == undefined) do try (materialClass = CoronaMtl) catch (materialClass = undefined)
        )
        if (rendererTag == "vray") do try (materialClass = VRayMtl) catch (materialClass = undefined)
        try (
            if (materialClass != undefined) do materialInstance = createInstance materialClass
        ) catch (materialInstance = undefined)
        if (materialInstance == undefined) do materialInstance = standardMaterial()
        return materialInstance
    ),

    fn assignBitmapToMaterial materialInstance bitmapMap = (
        local mapProperties = #(#baseTexmap, #texmapDiffuse, #texmap_diffuse, #diffuseMap)
        for mapProperty in mapProperties do (
            if (isProperty materialInstance mapProperty) do (
                try (
                    setProperty materialInstance mapProperty bitmapMap
                    try (showTextureMap materialInstance bitmapMap true) catch()
                    try (if (isProperty materialInstance #showInViewport) do setProperty materialInstance #showInViewport true) catch()
                    try (if (isProperty materialInstance #twoSided) do setProperty materialInstance #twoSided true) catch()
                    return true
                ) catch()
            )
        )
        return false
    ),

    fn createImagePlanes imageFilePaths placementData:undefined = (
        local imageDataArray = #()
        local totalWidth = 0.0
        local spacingSize = (units.decodeValue "1m") * 0.1
        for imageFilePath in imageFilePaths do (
            local openedBitmap = undefined
            try (openedBitmap = openBitmap imageFilePath) catch (openedBitmap = undefined)
            if (openedBitmap != undefined) then (
                local pixelWidth = openedBitmap.width as float
                local pixelHeight = openedBitmap.height as float
                close openedBitmap
                local longSide = units.decodeValue "1m"
                local planeWidth = longSide
                local planeHeight = longSide
                if (pixelWidth >= pixelHeight) then (
                    planeHeight = longSide * pixelHeight / pixelWidth
                ) else (
                    planeWidth = longSide * pixelWidth / pixelHeight
                )
                append imageDataArray #(imageFilePath, planeWidth, planeHeight)
                totalWidth += planeWidth
            ) else (
                addLog ("Could not open bitmap: " + imageFilePath) severityLevel:3
            )
        )
        if (imageDataArray.count == 0) do return false
        totalWidth += spacingSize * (imageDataArray.count - 1)
        local currentX = -totalWidth * 0.5
        local createdPlanes = #()
        for imageData in imageDataArray do (
            local imageFilePath = imageData[1]
            local planeWidth = imageData[2]
            local planeHeight = imageData[3]
            local planeNode = plane width:planeWidth length:planeHeight widthsegs:1 lengthsegs:1 mapcoords:true
            planeNode.rotation = eulerAngles -90 0 0
            planeNode.pos = [currentX + planeWidth * 0.5, 0, planeHeight * 0.5]
            planeNode.name = uniqueName ("DROP_" + (dotNetClass "System.IO.Path").GetFileNameWithoutExtension imageFilePath + "_")
            local bitmapMap = bitmapTexture filename:imageFilePath
            local materialInstance = createMaterialForRenderer()
            materialInstance.name = uniqueName ("DROP_MTL_" + (dotNetClass "System.IO.Path").GetFileNameWithoutExtension imageFilePath + "_")
            if (assignBitmapToMaterial materialInstance bitmapMap) then (
                planeNode.material = materialInstance
            ) else (
                addLog ("No supported bitmap slot was found on material: " + materialInstance.name) severityLevel:3
            )
            append createdPlanes planeNode
            currentX += planeWidth + spacingSize
        )
        if (placementData != undefined and not (placeSceneNodeGroup createdPlanes placementData)) do addLog "Could not calculate image bounds; horizontal placement was preserved." severityLevel:2
        if (settingsData.createUniqueLayer) do assignNodesToUniqueLayer createdPlanes imageFilePaths[1]
        try (
            select createdPlanes
            max tool zoomextents all
        ) catch (
            try (select createdPlanes; max tool zoomextents) catch (addLog "Viewport zoom could not be completed." severityLevel:2)
        )
        if (not settingsData.neverShowOrientationPanel and orientationForm == undefined) do showOrientationForm()
        redrawViews()
        addLog ("Created " + (createdPlanes.count as string) + " image plane(s).") severityLevel:1
        return true
    ),

    fn getOrCreateExtractionFolder baseFolderPath desiredFolderName = (
        local normalizedBaseFolder = normalizeFolderPath baseFolderPath
        if (not (dotNetClass "System.IO.Directory").Exists normalizedBaseFolder) do (
            (dotNetClass "System.IO.Directory").CreateDirectory normalizedBaseFolder
        )
        local extractionFolderPath = normalizedBaseFolder + desiredFolderName
        if (not (dotNetClass "System.IO.Directory").Exists extractionFolderPath) do (
            (dotNetClass "System.IO.Directory").CreateDirectory extractionFolderPath
        )
        return normalizeFolderPath extractionFolderPath
    ),

    fn getExtractionBaseFolder archiveFilePath = (
        if (settingsData.extractNextToArchive) do return ((dotNetClass "System.IO.Path").GetDirectoryName archiveFilePath)
        if (settingsData.customExtractFolder == "") do throw "The custom extraction folder is empty."
        return settingsData.customExtractFolder
    ),

    fn getExtractionRootPath archiveFilePath = (
        local archiveFolderName = (dotNetClass "System.IO.Path").GetFileNameWithoutExtension archiveFilePath
        return normalizeFolderPath ((normalizeFolderPath (getExtractionBaseFolder archiveFilePath)) + archiveFolderName)
    ),

    fn getExtractionRoot archiveFilePath = (
        local archiveFolderName = (dotNetClass "System.IO.Path").GetFileNameWithoutExtension archiveFilePath
        return getOrCreateExtractionFolder (getExtractionBaseFolder archiveFilePath) archiveFolderName
    ),

    fn removeEmptyFolder folderPath = (
        try (
            local directoryClass = dotNetClass "System.IO.Directory"
            if (not directoryClass.Exists folderPath) do return false
            if ((directoryClass.GetFileSystemEntries folderPath).count > 0) do return false
            directoryClass.Delete folderPath false
            return true
        ) catch()
        return false
    ),

    fn getRegistryApplicationPath executableFileName = (
        local registryClass = dotNetClass "Microsoft.Win32.Registry"
        local registryKeyPaths = #(
            "HKEY_LOCAL_MACHINE\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\" + executableFileName,
            "HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\App Paths\\" + executableFileName
        )
        for registryKeyPath in registryKeyPaths do (
            local executablePath = undefined
            try (executablePath = registryClass.GetValue registryKeyPath "" undefined) catch (executablePath = undefined)
            if (executablePath != undefined and (dotNetClass "System.IO.File").Exists (executablePath as string)) do return (executablePath as string)
        )
        return ""
    ),

    -- Full 7-Zip and the console Rar.exe / UnRAR.exe read a password from standard input. The WinRAR
    -- window program does not, so it is used only for archives without a password.
    fn makeRarProvider executablePath = (
        local pathClass = dotNetClass "System.IO.Path"
        local fileClass = dotNetClass "System.IO.File"
        local executableName = toLower (pathClass.GetFileNameWithoutExtension executablePath)
        local folderPath = pathClass.GetDirectoryName executablePath
        if (findString executableName "rar" == undefined) do (
            if (fileClass.Exists (pathClass.Combine folderPath "7z.dll")) do return (DropperArchiveProviderData providerType:#sevenzip executablePath:executablePath displayName:"7-Zip")
            return undefined
        )
        if (executableName == "rar" or executableName == "unrar") do return (DropperArchiveProviderData providerType:#rarconsole executablePath:executablePath displayName:"RAR")
        for consoleName in #("Rar.exe", "UnRAR.exe") do (
            local consolePath = pathClass.Combine folderPath consoleName
            if (fileClass.Exists consolePath) do return (DropperArchiveProviderData providerType:#rarconsole executablePath:consolePath displayName:"WinRAR")
        )
        return (DropperArchiveProviderData providerType:#winrar executablePath:executablePath displayName:"WinRAR")
    ),

    fn addExistingExecutable candidateExecutables executablePath = (
        if (executablePath != undefined and executablePath != "" and (dotNetClass "System.IO.File").Exists executablePath) do (
            appendIfUnique candidateExecutables executablePath
        )
        return candidateExecutables
    ),

    fn findRarProvider = (
        local candidateExecutables = #()
        local environmentClass = dotNetClass "System.Environment"
        local specialFolderClass = dotNetClass "System.Environment+SpecialFolder"
        local programFilesFolder = environmentClass.GetFolderPath specialFolderClass.ProgramFiles
        local programFilesX86Folder = environmentClass.GetFolderPath specialFolderClass.ProgramFilesX86
        addExistingExecutable candidateExecutables settingsData.customRarExecutable
        addExistingExecutable candidateExecutables (programFilesFolder + "\\7-Zip\\7z.exe")
        addExistingExecutable candidateExecutables (programFilesX86Folder + "\\7-Zip\\7z.exe")
        addExistingExecutable candidateExecutables (getRegistryApplicationPath "WinRAR.exe")
        addExistingExecutable candidateExecutables (getRegistryApplicationPath "UnRAR.exe")
        addExistingExecutable candidateExecutables (programFilesFolder + "\\WinRAR\\WinRAR.exe")
        addExistingExecutable candidateExecutables (programFilesFolder + "\\WinRAR\\UnRAR.exe")
        addExistingExecutable candidateExecutables (programFilesX86Folder + "\\WinRAR\\WinRAR.exe")
        for executablePath in candidateExecutables do (
            local providerData = makeRarProvider executablePath
            if (providerData != undefined) do return providerData
        )
        return undefined
    ),

    fn getBundledSevenZipProvider = (
        local bundledExecutablePath = scriptFolderPath + "bin\\7za.exe"
        if ((dotNetClass "System.IO.File").Exists bundledExecutablePath) do return (DropperArchiveProviderData providerType:#sevenzip executablePath:bundledExecutablePath displayName:"Bundled 7-Zip")
        return undefined
    ),

    fn getArchiveProvider archiveFilePath = (
        local fileExtension = toLower ((dotNetClass "System.IO.Path").GetExtension archiveFilePath)
        if (fileExtension == ".zip") do return (DropperArchiveProviderData providerType:#dotnetzip executablePath:"" displayName:"Windows ZIP")
        if (fileExtension == ".7z") do return getBundledSevenZipProvider()
        if (fileExtension == ".rar") do return findRarProvider()
        return undefined
    ),

    fn cleanupStagingFolder stagingFolderPath = (
        if (stagingFolderPath == undefined or stagingFolderPath == "") do return false
        local fullStagingPath = (dotNetClass "System.IO.Path").GetFullPath stagingFolderPath
        local expectedPrefix = toLower ((dotNetClass "System.IO.Path").Combine ((dotNetClass "System.IO.Path").GetTempPath()) "DropperStaging_")
        if (findString (toLower fullStagingPath) expectedPrefix != 1) do return false
        try (
            if ((dotNetClass "System.IO.Directory").Exists fullStagingPath) do (dotNetClass "System.IO.Directory").Delete fullStagingPath true
        ) catch()
        return true
    ),

    -- inputContent is written to the tool's standard input (used for archive passwords, so they never
    -- appear on a command line). Standard input is always closed, so a tool can never wait for a prompt.
    fn runResponsiveProcess executablePath argumentContent displayName inputContent:undefined captureOutput:false = (
        local processResult = DropperProcessResultData()
        local processInfo = dotNetObject "System.Diagnostics.ProcessStartInfo"
        processInfo.FileName = executablePath
        processInfo.Arguments = argumentContent
        processInfo.UseShellExecute = false
        processInfo.CreateNoWindow = true
        processInfo.RedirectStandardInput = true
        if (captureOutput) do (
            processInfo.RedirectStandardOutput = true
            processInfo.RedirectStandardError = true
        )
        local processObject = undefined
        try (processObject = (dotNetClass "System.Diagnostics.Process").Start processInfo) catch (
            addLog ("Could not start " + displayName + ".") severityLevel:3
            return processResult
        )
        local outputTask = undefined
        local errorTask = undefined
        if (captureOutput) do (
            try (outputTask = processObject.StandardOutput.ReadToEndAsync()) catch (outputTask = undefined)
            try (errorTask = processObject.StandardError.ReadToEndAsync()) catch (errorTask = undefined)
        )
        if (inputContent != undefined) do (
            try (
                local inputWriter = dotNetObject "System.IO.StreamWriter" processObject.StandardInput.BaseStream (dotNetObject "System.Text.UTF8Encoding" false)
                inputWriter.Write (inputContent + "\n")
                inputWriter.Flush()
                inputWriter.Dispose()
            ) catch()
        )
        try (processObject.StandardInput.Close()) catch()
        while (not processObject.HasExited and not isCancelRequested) do (
            (dotNetClass "System.Windows.Forms.Application").DoEvents()
            (dotNetClass "System.Threading.Thread").Sleep 30
        )
        if (isCancelRequested and not processObject.HasExited) do (
            try (processObject.Kill()) catch()
            processResult.isCancelled = true
        )
        try (processObject.WaitForExit 5000) catch()
        try (processResult.exitCode = processObject.ExitCode) catch()
        if (outputTask != undefined) do try (processResult.outputText = outputTask.Result as string) catch()
        if (errorTask != undefined) do try (processResult.errorText = errorTask.Result as string) catch()
        try (processObject.Dispose()) catch()
        return processResult
    ),

    -- Quotes one command-line argument with the standard Windows rules, so quotes and backslashes survive.
    fn quoteProcessArgument argumentText = (
        local quotedText = "\""
        local backslashCount = 0
        for charIndex in 1 to argumentText.count do (
            local currentCharacter = argumentText[charIndex]
            if (currentCharacter == "\\") then (
                backslashCount += 1
            ) else if (currentCharacter == "\"") then (
                for slashIndex in 1 to (backslashCount * 2 + 1) do quotedText += "\\"
                quotedText += "\""
                backslashCount = 0
            ) else (
                for slashIndex in 1 to backslashCount do quotedText += "\\"
                quotedText += currentCharacter
                backslashCount = 0
            )
        )
        for slashIndex in 1 to (backslashCount * 2) do quotedText += "\\"
        quotedText += "\""
        return quotedText
    ),

    -- File paths cannot contain quotes; plain quoting keeps the form WinRAR and 7-Zip already accept.
    fn quoteFilePath filePath = (
        return ("\"" + filePath + "\"")
    ),

    fn outputMentionsWrongPassword processResult = (
        local combinedText = toLower (processResult.outputText + "\n" + processResult.errorText)
        if (findString combinedText "wrong password" != undefined) do return true
        if (findString combinedText "password is incorrect" != undefined) do return true
        return (findString combinedText "incorrect password" != undefined)
    ),

    fn hasNonAsciiCharacters textContent = (
        for charIndex in 1 to textContent.count do (
            if ((bit.charAsInt textContent[charIndex]) > 127) do return true
        )
        return false
    ),

    -- The provider that can check a password: the bundled 7-Zip for ZIP and 7Z, and the RAR provider for RAR.
    fn getPasswordProvider archiveFilePath = (
        local fileExtension = toLower ((dotNetClass "System.IO.Path").GetExtension archiveFilePath)
        if (fileExtension == ".zip" or fileExtension == ".7z") do return getBundledSevenZipProvider()
        if (fileExtension == ".rar") do return findRarProvider()
        return undefined
    ),

    fn commitProbeEntry probeData entryPath entrySize isEntryEncrypted isEntryFolder smallestSize = (
        if (entryPath == "" or not isEntryEncrypted) do return smallestSize
        probeData.isProtected = true
        if (isEntryFolder or entrySize <= 0) do return smallestSize
        if (smallestSize < 0 or entrySize < smallestSize) do (
            probeData.testEntryName = entryPath
            return entrySize
        )
        return smallestSize
    ),

    -- Finds out whether an archive is protected without asking for anything: a placeholder password
    -- is passed, so the tool never waits for input. For 7-Zip it also picks the smallest protected
    -- file, so a password can be checked quickly without testing a large archive.
    fn probeArchive providerData archiveFilePath = (
        local probeData = DropperArchiveProbeData()
        if (providerData.providerType == #winrar) do (
            local winrarResult = runResponsiveProcess providerData.executablePath ("t -inul -p- " + quoteFilePath archiveFilePath) providerData.displayName
            probeData.isProtected = (winrarResult.exitCode == 11)
            return probeData
        )
        if (providerData.providerType == #rarconsole) do (
            local rarResult = runResponsiveProcess providerData.executablePath ("lt -p- -idc " + quoteFilePath archiveFilePath) providerData.displayName captureOutput:true
            if (rarResult.exitCode == 11) then (
                probeData.isProtected = true
                probeData.isHeaderEncrypted = true
            ) else (
                probeData.isProtected = (findString (toLower rarResult.outputText) "flags: encrypted" != undefined)
            )
            return probeData
        )
        local listResult = runResponsiveProcess providerData.executablePath ("l -slt -bd -y -pDropperPasswordProbe " + quoteFilePath archiveFilePath) providerData.displayName captureOutput:true
        local separatorIndex = findString listResult.outputText "\n----------"
        if (separatorIndex == undefined) do (
            if (outputMentionsWrongPassword listResult) do (
                probeData.isProtected = true
                probeData.isHeaderEncrypted = true
            )
            return probeData
        )
        local entryText = substring listResult.outputText separatorIndex -1
        local smallestSize = -1
        local entryPath = ""
        local entrySize = 0
        local isEntryEncrypted = false
        local isEntryFolder = false
        for outputLine in (filterString entryText "\r\n") do (
            if (outputLine.count > 7 and substring outputLine 1 7 == "Path = ") then (
                smallestSize = commitProbeEntry probeData entryPath entrySize isEntryEncrypted isEntryFolder smallestSize
                entryPath = substring outputLine 8 -1
                entrySize = 0
                isEntryEncrypted = false
                isEntryFolder = false
            ) else if (outputLine.count > 7 and substring outputLine 1 7 == "Size = ") then (
                try (entrySize = (substring outputLine 8 -1) as float) catch (entrySize = 0)
                if (entrySize == undefined) do entrySize = 0
            ) else if (outputLine == "Encrypted = +") then (
                isEntryEncrypted = true
            ) else if (outputLine == "Folder = +") do (
                isEntryFolder = true
            )
        )
        commitProbeEntry probeData entryPath entrySize isEntryEncrypted isEntryFolder smallestSize
        if (not probeData.isProtected and outputMentionsWrongPassword listResult) do probeData.isProtected = true
        return probeData
    ),

    -- Returns #accepted, #wrong, #failed, #cancelled or #unsupported. The password goes only to the
    -- tool's standard input: it never appears on a command line, in the log or in a message.
    fn testArchivePassword providerData archiveFilePath probeData passwordText = (
        if (providerData.providerType == #winrar) do return #unsupported
        local testResult = undefined
        if (providerData.providerType == #rarconsole) then (
            testResult = runResponsiveProcess providerData.executablePath ("t -idq -y " + quoteFilePath archiveFilePath) providerData.displayName inputContent:passwordText captureOutput:true
        ) else (
            local testArguments = ""
            if (probeData.isHeaderEncrypted) then (
                testArguments = "l -slt -bd -y -sccUTF-8 " + quoteFilePath archiveFilePath
            ) else (
                testArguments = "t -bd -y -sccUTF-8 " + quoteFilePath archiveFilePath
                if (probeData.testEntryName != "") do testArguments += " " + quoteProcessArgument ("-i!" + probeData.testEntryName)
            )
            testResult = runResponsiveProcess providerData.executablePath testArguments providerData.displayName inputContent:passwordText captureOutput:true
            local isNothingTested = (testResult.exitCode == 0 and findString (toLower testResult.outputText) "no files to process" != undefined)
            if (isNothingTested and not testResult.isCancelled) do (
                testResult = runResponsiveProcess providerData.executablePath ("t -bd -y -sccUTF-8 " + quoteFilePath archiveFilePath) providerData.displayName inputContent:passwordText captureOutput:true
            )
        )
        if (testResult.isCancelled) do return #cancelled
        if (testResult.exitCode == 0) do return #accepted
        if (providerData.providerType == #rarconsole and testResult.exitCode == 11) do return #wrong
        if (outputMentionsWrongPassword testResult) do return #wrong
        return #failed
    ),

    -- One window for all locked archives. Returns DropperPasswordPromptData; the typed text is never logged.
    fn askArchivePasswords archiveNames messageText = (
        local promptData = DropperPasswordPromptData()
        local dialogResultClass = dotNetClass "System.Windows.Forms.DialogResult"
        local passwordForm = dotNetObject "System.Windows.Forms.Form"
        passwordForm.Text = "Password-protected archives"
        passwordForm.FormBorderStyle = (dotNetClass "System.Windows.Forms.FormBorderStyle").FixedToolWindow
        passwordForm.ClientSize = dotNetObject "System.Drawing.Size" 420 296
        passwordForm.StartPosition = if (mainForm != undefined) then (dotNetClass "System.Windows.Forms.FormStartPosition").CenterParent else (dotNetClass "System.Windows.Forms.FormStartPosition").CenterScreen
        passwordForm.ShowInTaskbar = false
        passwordForm.TopMost = true
        applyFormTheme passwordForm

        local headerLabel = dotNetObject "System.Windows.Forms.Label"
        headerLabel.Location = dotNetObject "System.Drawing.Point" 14 12
        headerLabel.Size = dotNetObject "System.Drawing.Size" 392 18
        headerLabel.ForeColor = themeTextColor()
        headerLabel.Text = "These archives are protected with a password:"
        passwordForm.Controls.Add headerLabel

        local archiveList = dotNetObject "System.Windows.Forms.ListBox"
        archiveList.Location = dotNetObject "System.Drawing.Point" 14 34
        archiveList.Size = dotNetObject "System.Drawing.Size" 392 96
        archiveList.IntegralHeight = false
        archiveList.SelectionMode = (dotNetClass "System.Windows.Forms.SelectionMode").MultiExtended
        archiveList.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").FixedSingle
        archiveList.BackColor = themeInputColor()
        archiveList.ForeColor = themeTextColor()
        for archiveName in archiveNames do archiveList.Items.Add archiveName
        passwordForm.Controls.Add archiveList
        if (archiveNames.count > 0) do archiveList.SelectedIndex = 0

        local hintLabel = dotNetObject "System.Windows.Forms.Label"
        hintLabel.Location = dotNetObject "System.Drawing.Point" 14 136
        hintLabel.Size = dotNetObject "System.Drawing.Size" 392 32
        hintLabel.ForeColor = themeMutedTextColor()
        hintLabel.Text = "Dropper tries the password on every archive in the list. To leave archives out, select them and press Skip."
        passwordForm.Controls.Add hintLabel

        local passwordBorderPanel = dotNetObject "System.Windows.Forms.Panel"
        passwordBorderPanel.Location = dotNetObject "System.Drawing.Point" 14 172
        passwordBorderPanel.Size = dotNetObject "System.Drawing.Size" 392 26
        passwordBorderPanel.BackColor = themeInputBorderColor()
        passwordForm.Controls.Add passwordBorderPanel

        local passwordBox = dotNetObject "System.Windows.Forms.TextBox"
        applyTextInputTheme passwordBox
        passwordBox.Multiline = false
        passwordBox.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        passwordBox.Location = dotNetObject "System.Drawing.Point" 6 5
        passwordBox.Size = dotNetObject "System.Drawing.Size" 380 18
        passwordBox.UseSystemPasswordChar = true
        passwordBorderPanel.Controls.Add passwordBox

        local messageLabel = dotNetObject "System.Windows.Forms.Label"
        messageLabel.Location = dotNetObject "System.Drawing.Point" 14 204
        messageLabel.Size = dotNetObject "System.Drawing.Size" 392 18
        messageLabel.ForeColor = themeAccentColor()
        messageLabel.Text = messageText
        messageLabel.Visible = (messageText != "")
        passwordForm.Controls.Add messageLabel

        local storeLabel = dotNetObject "System.Windows.Forms.Label"
        storeLabel.Location = dotNetObject "System.Drawing.Point" 14 226
        storeLabel.Size = dotNetObject "System.Drawing.Size" 392 18
        storeLabel.ForeColor = themeMutedTextColor()
        storeLabel.Text = "A password that fits is saved on this computer, encrypted by Windows."
        passwordForm.Controls.Add storeLabel

        local openButton = dotNetObject "System.Windows.Forms.Button"
        openButton.Text = "Open"
        openButton.Location = dotNetObject "System.Drawing.Point" 180 256
        openButton.Size = dotNetObject "System.Drawing.Size" 86 28
        openButton.DialogResult = dialogResultClass.OK
        applyButtonTheme openButton accentButton:true
        passwordForm.Controls.Add openButton

        local skipButton = dotNetObject "System.Windows.Forms.Button"
        skipButton.Text = "Skip"
        skipButton.Location = dotNetObject "System.Drawing.Point" 272 256
        skipButton.Size = dotNetObject "System.Drawing.Size" 62 28
        skipButton.DialogResult = dialogResultClass.No
        applyButtonTheme skipButton
        passwordForm.Controls.Add skipButton

        local skipAllButton = dotNetObject "System.Windows.Forms.Button"
        skipAllButton.Text = "Skip all"
        skipAllButton.Location = dotNetObject "System.Drawing.Point" 340 256
        skipAllButton.Size = dotNetObject "System.Drawing.Size" 66 28
        skipAllButton.DialogResult = dialogResultClass.Abort
        applyButtonTheme skipAllButton
        passwordForm.Controls.Add skipAllButton

        passwordForm.AcceptButton = openButton
        -- Tab order puts the caret in the password field when the window opens; setting ActiveControl
        -- before the window is shown can throw in newer .NET versions.
        passwordBorderPanel.TabIndex = 0
        passwordBox.TabIndex = 0
        openButton.TabIndex = 1
        skipButton.TabIndex = 2
        skipAllButton.TabIndex = 3
        archiveList.TabIndex = 4

        local dialogResult = undefined
        try (
            if (mainForm != undefined) then (dialogResult = passwordForm.ShowDialog mainForm) else (dialogResult = passwordForm.ShowDialog())
        ) catch (dialogResult = undefined)
        if (dialogResult == undefined) then (
            promptData.action = #failed
        ) else if (dialogResult == dialogResultClass.OK) then (
            promptData.action = #try
            promptData.passwordText = passwordBox.Text as string
        ) else if (dialogResult == dialogResultClass.No) then (
            promptData.action = #skip
            for selectionIndex in 1 to archiveList.SelectedIndices.Count do append promptData.selectedIndices (archiveList.SelectedIndices.Item[selectionIndex - 1] + 1)
        ) else (
            promptData.action = #skipAll
        )
        try (passwordBox.Text = "") catch()
        try (passwordForm.Dispose()) catch()
        return promptData
    ),

    fn getPendingArchives passwordSession = (
        local pendingArchives = #()
        for protectedArchive in passwordSession.protectedArchives do (
            if (protectedArchive.state == #pending) do append pendingArchives protectedArchive
        )
        return pendingArchives
    ),

    fn addFittingPassword passwordSession passwordText = (
        for fittingPassword in passwordSession.fittingPasswords do (
            if (isSamePassword fittingPassword passwordText) do return false
        )
        append passwordSession.fittingPasswords passwordText
        return true
    ),

    fn skipProtectedArchive passwordSession protectedArchive = (
        protectedArchive.state = #skipped
        protectedArchive.passwordText = undefined
        append passwordSession.skippedArchiveNames protectedArchive.fileName
        addLog ("Skipped password-protected archive: " + protectedArchive.fileName) severityLevel:2
        return true
    ),

    -- Tries one password on every archive that is still locked. Returns the names it opened.
    fn tryPasswordOnPending passwordSession passwordText = (
        local openedNames = #()
        for protectedArchive in passwordSession.protectedArchives while (not isCancelRequested) do (
            if (protectedArchive.state == #pending) do (
                setStatus ("Checking the password for " + protectedArchive.fileName)
                local passwordState = testArchivePassword protectedArchive.providerData protectedArchive.archiveFilePath protectedArchive.probeData passwordText
                if (passwordState == #accepted) do (
                    protectedArchive.state = #unlocked
                    protectedArchive.passwordText = passwordText
                    append openedNames protectedArchive.fileName
                    addLog ("Password accepted for: " + protectedArchive.fileName) severityLevel:1
                )
            )
        )
        if (openedNames.count > 0) do addFittingPassword passwordSession passwordText
        return openedNames
    ),

    -- Before anything is extracted: finds the protected archives among the dropped files.
    fn scanProtectedArchives sourceFilePaths passwordSession = (
        local pathClass = dotNetClass "System.IO.Path"
        for sourceFilePath in sourceFilePaths while (not isCancelRequested) do (
            if ((dotNetClass "System.IO.File").Exists sourceFilePath and isArchiveExtension (toLower (pathClass.GetExtension sourceFilePath))) do (
                local providerData = getPasswordProvider sourceFilePath
                if (providerData != undefined) do (
                    local fileName = pathClass.GetFileName sourceFilePath
                    setStatus ("Checking " + fileName)
                    local probeData = probeArchive providerData sourceFilePath
                    if (probeData.isProtected) do (
                        append passwordSession.protectedArchives (DropperProtectedArchiveData archiveFilePath:sourceFilePath fileName:fileName providerData:providerData probeData:probeData)
                    )
                )
            )
        )
        return passwordSession.protectedArchives.count
    ),

    -- Saved passwords are tried silently first. Whatever is still locked is shown once, in one window,
    -- and each typed password is tried on all of those archives at once.
    fn unlockProtectedArchives passwordSession = (
        local pendingArchives = getPendingArchives passwordSession
        if (pendingArchives.count == 0) do return true
        addLog ("Password-protected archives: " + (pendingArchives.count as string))
        for protectedArchive in pendingArchives do (
            if (protectedArchive.providerData.providerType == #winrar) do (
                addLog ("Install 7-Zip (7-zip.org) to open password-protected RAR archives: " + protectedArchive.fileName) severityLevel:2
                skipProtectedArchive passwordSession protectedArchive
            )
        )

        local savedPasswords = loadSavedPasswords()
        for savedPassword in savedPasswords while ((getPendingArchives passwordSession).count > 0 and not isCancelRequested) do (
            local openedNames = tryPasswordOnPending passwordSession savedPassword.passwordText
            if (openedNames.count > 0) do rememberPassword savedPassword.passwordText openedNames[1]
        )
        for savedPassword in savedPasswords do savedPassword.passwordText = ""
        savedPasswords = #()

        local messageText = ""
        local isPromptFinished = false
        while (not isPromptFinished and not isCancelRequested) do (
            pendingArchives = getPendingArchives passwordSession
            if (pendingArchives.count == 0) then (
                isPromptFinished = true
            ) else (
                local archiveNames = for protectedArchive in pendingArchives collect protectedArchive.fileName
                setStatus "Waiting for an archive password"
                local promptData = askArchivePasswords archiveNames messageText
                messageText = ""
                case promptData.action of (
                    #try: (
                        if (promptData.passwordText == undefined or promptData.passwordText == "") then (
                            messageText = "Enter a password first."
                        ) else (
                            local openedNames = tryPasswordOnPending passwordSession promptData.passwordText
                            if (openedNames.count > 0) then (
                                rememberPassword promptData.passwordText openedNames[1]
                                messageText = "The password opened " + (openedNames.count as string) + " archive(s). Some are still locked."
                            ) else (
                                addLog "Wrong password: it did not open any of the archives." severityLevel:2
                                messageText = "Wrong password. It did not open any of these archives."
                                local hasRarConsole = false
                                for protectedArchive in pendingArchives do (
                                    if (protectedArchive.providerData.providerType == #rarconsole) do hasRarConsole = true
                                )
                                if (hasRarConsole and hasNonAsciiCharacters promptData.passwordText) do (
                                    addLog "WinRAR takes only English letters, digits and symbols from Dropper. Install 7-Zip (7-zip.org) for other RAR passwords." severityLevel:2
                                )
                            )
                        )
                    )
                    #skip: (
                        if (promptData.selectedIndices.count == 0) then (
                            messageText = "Select the archives to skip."
                        ) else (
                            for selectedIndex in promptData.selectedIndices do skipProtectedArchive passwordSession pendingArchives[selectedIndex]
                        )
                    )
                    #failed: (
                        addLog "Could not show the password window." severityLevel:3
                        for protectedArchive in pendingArchives do skipProtectedArchive passwordSession protectedArchive
                    )
                    default: (
                        for protectedArchive in pendingArchives do skipProtectedArchive passwordSession protectedArchive
                    )
                )
                promptData.passwordText = undefined
            )
        )
        return true
    ),

    fn findProtectedArchive passwordSession archiveFilePath = (
        local archivePathLower = toLower archiveFilePath
        for protectedArchive in passwordSession.protectedArchives do (
            if (toLower protectedArchive.archiveFilePath == archivePathLower) do return protectedArchive
        )
        return undefined
    ),

    -- An archive found inside another one: try the passwords that fit in this drop and the saved ones.
    -- No window is shown in the middle of the work; when nothing fits, the archive is skipped and counted.
    fn checkNestedArchive archiveFilePath passwordSession = (
        local providerData = getPasswordProvider archiveFilePath
        if (providerData == undefined) do return undefined
        local probeData = probeArchive providerData archiveFilePath
        if (not probeData.isProtected) do return undefined
        local fileName = (dotNetClass "System.IO.Path").GetFileName archiveFilePath
        local protectedArchive = DropperProtectedArchiveData archiveFilePath:archiveFilePath fileName:fileName providerData:providerData probeData:probeData
        append passwordSession.protectedArchives protectedArchive
        addLog ("Password-protected archive inside an archive: " + fileName)
        if (providerData.providerType != #winrar) do (
            local candidatePasswords = for fittingPassword in passwordSession.fittingPasswords collect fittingPassword
            for savedPassword in loadSavedPasswords() do (
                local isKnown = false
                for candidatePassword in candidatePasswords do (
                    if (isSamePassword candidatePassword savedPassword.passwordText) do isKnown = true
                )
                if (not isKnown) do append candidatePasswords savedPassword.passwordText
            )
            setStatus ("Checking the password for " + fileName)
            for candidatePassword in candidatePasswords while (protectedArchive.state == #pending and not isCancelRequested) do (
                if ((testArchivePassword providerData archiveFilePath probeData candidatePassword) == #accepted) do (
                    protectedArchive.state = #unlocked
                    protectedArchive.passwordText = candidatePassword
                    addFittingPassword passwordSession candidatePassword
                    rememberPassword candidatePassword fileName
                    addLog ("Password accepted for: " + fileName) severityLevel:1
                )
            )
            candidatePasswords = #()
        )
        if (protectedArchive.state == #pending and not isCancelRequested) do skipProtectedArchive passwordSession protectedArchive
        return protectedArchive
    ),

    fn clearPasswordSession passwordSession = (
        if (passwordSession == undefined) do return false
        for protectedArchive in passwordSession.protectedArchives do protectedArchive.passwordText = undefined
        passwordSession.fittingPasswords = #()
        return true
    ),

    -- Error text can quote values, so any password of this drop is masked before it reaches the log.
    fn getMaskedExceptionText = (
        local exceptionText = getCurrentException() as string
        if (dropPasswordSession == undefined) do return exceptionText
        for fittingPassword in dropPasswordSession.fittingPasswords do (
            if (fittingPassword != "") do exceptionText = substituteString exceptionText fittingPassword "***"
        )
        return exceptionText
    ),

    fn copyStagedOutput stagedOutputPath targetFolderPath = (
        local searchOption = (dotNetClass "System.IO.SearchOption").AllDirectories
        local stagedRoot = normalizeFolderPath ((dotNetClass "System.IO.Path").GetFullPath stagedOutputPath)
        local targetRoot = normalizeFolderPath ((dotNetClass "System.IO.Path").GetFullPath targetFolderPath)
        local stagedFiles = (dotNetClass "System.IO.Directory").GetFiles stagedRoot "*" searchOption
        for stagedFilePath in stagedFiles do (
            local relativeFilePath = substring stagedFilePath (stagedRoot.count + 1) -1
            local destinationFilePath = (dotNetClass "System.IO.Path").Combine targetRoot relativeFilePath
            local destinationFolderPath = (dotNetClass "System.IO.Path").GetDirectoryName destinationFilePath
            if (not (dotNetClass "System.IO.Directory").Exists destinationFolderPath) do (dotNetClass "System.IO.Directory").CreateDirectory destinationFolderPath
            (dotNetClass "System.IO.File").Copy stagedFilePath destinationFilePath true
        )
        return true
    ),

    -- passwordText is undefined for an archive without a password. It goes only to standard input.
    fn extractWithExternalProvider archiveTask providerData passwordText = (
        local stagingFolderPath = (dotNetClass "System.IO.Path").Combine ((dotNetClass "System.IO.Path").GetTempPath()) ("DropperStaging_" + createGuidString())
        local stagedOutputPath = (dotNetClass "System.IO.Path").Combine stagingFolderPath "out"
        (dotNetClass "System.IO.Directory").CreateDirectory stagedOutputPath
        local stagedArchivePath = (dotNetClass "System.IO.Path").Combine stagingFolderPath ("input" + (dotNetClass "System.IO.Path").GetExtension archiveTask.sourceFilePath)
        try ((dotNetClass "System.IO.File").Copy archiveTask.sourceFilePath stagedArchivePath false) catch (
            addLog ("Could not create an ASCII archive copy: " + (getCurrentException() as string)) severityLevel:3
            cleanupStagingFolder stagingFolderPath
            return false
        )
        local archiveFileName = (dotNetClass "System.IO.Path").GetFileName archiveTask.sourceFilePath
        local extractArguments = ""
        local stdinPassword = undefined
        if (providerData.providerType == #sevenzip) then (
            extractArguments = "x -bd -y "
            if (passwordText != undefined) do extractArguments += "-sccUTF-8 "
            extractArguments += quoteFilePath stagedArchivePath + " -o" + quoteFilePath stagedOutputPath
            stdinPassword = passwordText
        ) else if (providerData.providerType == #rarconsole) then (
            extractArguments = "x -idq -y "
            if (passwordText == undefined) do extractArguments += "-p- "
            extractArguments += quoteFilePath stagedArchivePath + " " + quoteFilePath (normalizeFolderPath stagedOutputPath)
            stdinPassword = passwordText
        ) else (
            -- The WinRAR window program is used only without a password; it never gets one.
            if (passwordText != undefined) do (
                addLog ("Install 7-Zip (7-zip.org) to open password-protected RAR archives: " + archiveFileName) severityLevel:2
                cleanupStagingFolder stagingFolderPath
                return false
            )
            extractArguments = "x -y -inul -p- " + quoteFilePath stagedArchivePath + " " + quoteFilePath (normalizeFolderPath stagedOutputPath)
        )
        passwordText = undefined
        setStatus ("Extracting " + archiveFileName)
        local extractResult = runResponsiveProcess providerData.executablePath extractArguments providerData.displayName inputContent:stdinPassword
        stdinPassword = undefined
        if (extractResult.exitCode != 0) do (
            if (not extractResult.isCancelled) do addLog (providerData.displayName + " could not extract: " + archiveTask.sourceFilePath) severityLevel:3
            cleanupStagingFolder stagingFolderPath
            return false
        )
        local isSuccessful = false
        try (
            copyStagedOutput stagedOutputPath archiveTask.targetFolderPath
            isSuccessful = true
        ) catch (
            addLog ("Could not move extracted files: " + (getCurrentException() as string)) severityLevel:3
            isSuccessful = false
        )
        cleanupStagingFolder stagingFolderPath
        return isSuccessful
    ),

    fn extractZipArchive archiveTask = (
        local isSuccessful = false
        local zipFileStream = undefined
        local zipArchiveObject = undefined
        try (
            dotNet.loadAssembly "System.IO.Compression"
            dotNet.loadAssembly "System.IO.Compression.FileSystem"
            zipFileStream = (dotNetClass "System.IO.File").OpenRead archiveTask.sourceFilePath
            zipArchiveObject = dotNetObject "System.IO.Compression.ZipArchive" zipFileStream ((dotNetClass "System.IO.Compression.ZipArchiveMode").Read) false
            local targetRoot = normalizeFolderPath ((dotNetClass "System.IO.Path").GetFullPath archiveTask.targetFolderPath)
            for entryIndex in 0 to (zipArchiveObject.Entries.Count - 1) while (not isCancelRequested) do (
                local archiveEntry = zipArchiveObject.Entries.Item[entryIndex]
                local destinationPath = (dotNetClass "System.IO.Path").GetFullPath ((dotNetClass "System.IO.Path").Combine targetRoot archiveEntry.FullName)
                if (findString (toLower destinationPath) (toLower targetRoot) != 1) do throw "ZIP entry attempted to leave the extraction folder."
                if (archiveEntry.Name == "") then (
                    (dotNetClass "System.IO.Directory").CreateDirectory destinationPath
                ) else (
                    local destinationFolderPath = (dotNetClass "System.IO.Path").GetDirectoryName destinationPath
                    if (not (dotNetClass "System.IO.Directory").Exists destinationFolderPath) do (dotNetClass "System.IO.Directory").CreateDirectory destinationFolderPath
                    local inputStream = archiveEntry.Open()
                    local outputStream = (dotNetClass "System.IO.File").Create destinationPath
                    inputStream.CopyTo outputStream
                    outputStream.Dispose()
                    inputStream.Dispose()
                )
                if (mod entryIndex 8 == 0) do (dotNetClass "System.Windows.Forms.Application").DoEvents()
            )
            isSuccessful = not isCancelRequested
        ) catch (
            addLog ("ZIP extraction failed: " + (getCurrentException() as string)) severityLevel:3
            isSuccessful = false
        )
        try (if (zipArchiveObject != undefined) do zipArchiveObject.Dispose()) catch()
        try (if (zipFileStream != undefined) do zipFileStream.Dispose()) catch()
        return isSuccessful
    ),

    fn extractArchiveTask archiveTask passwordSession = (
        local protectedArchive = findProtectedArchive passwordSession archiveTask.sourceFilePath
        if (protectedArchive == undefined and not archiveTask.isTopLevel) do protectedArchive = checkNestedArchive archiveTask.sourceFilePath passwordSession
        if (protectedArchive != undefined) do (
            if (protectedArchive.state != #unlocked) do (
                archiveTask.isSkippedByUser = true
                return false
            )
            return extractWithExternalProvider archiveTask protectedArchive.providerData protectedArchive.passwordText
        )
        local providerData = getArchiveProvider archiveTask.sourceFilePath
        if (providerData == undefined) do (
            local fileExtension = toLower ((dotNetClass "System.IO.Path").GetExtension archiveTask.sourceFilePath)
            if (fileExtension == ".rar") then (
                addLog "No RAR-compatible 7-Zip or WinRAR installation was found." severityLevel:3
            ) else (
                addLog ("Required archive provider is missing: " + archiveTask.sourceFilePath) severityLevel:3
            )
            return false
        )
        if (providerData.providerType == #dotnetzip) then (
            if (getBundledSevenZipProvider() == undefined) do (
                addLog "The bundled 7-Zip is missing; password-protected ZIP files cannot be opened. Reinstall Dropper to restore it." severityLevel:2
            )
            setStatus ("Extracting " + (dotNetClass "System.IO.Path").GetFileName archiveTask.sourceFilePath)
            return extractZipArchive archiveTask
        )
        return extractWithExternalProvider archiveTask providerData undefined
    ),

    fn queueNestedArchives archiveTasks completedTask = (
        if (completedTask.depth >= 5) do return archiveTasks
        local searchOption = (dotNetClass "System.IO.SearchOption").AllDirectories
        local nestedArchivePaths = #()
        for archivePattern in #("*.zip", "*.rar", "*.7z") do join nestedArchivePaths ((dotNetClass "System.IO.Directory").GetFiles completedTask.targetFolderPath archivePattern searchOption)
        for nestedArchivePath in nestedArchivePaths do (
            local nestedFolderName = (dotNetClass "System.IO.Path").GetFileNameWithoutExtension nestedArchivePath + "_extracted"
            local nestedTargetFolder = getOrCreateExtractionFolder ((dotNetClass "System.IO.Path").GetDirectoryName nestedArchivePath) nestedFolderName
            append archiveTasks (DropperArchiveTaskData sourceFilePath:nestedArchivePath targetFolderPath:nestedTargetFolder depth:(completedTask.depth + 1) isTopLevel:false)
        )
        return archiveTasks
    ),

    fn extractArchiveTree archiveFilePath extractionRoot = (
        local archiveTasks = #(DropperArchiveTaskData sourceFilePath:archiveFilePath targetFolderPath:extractionRoot depth:0 isTopLevel:true)
        local passwordSession = dropPasswordSession
        if (passwordSession == undefined) do passwordSession = DropperPasswordSessionData()
        local isTreeExtracted = true
        local taskIndex = 1
        while (taskIndex <= archiveTasks.count and not isCancelRequested and isTreeExtracted) do (
            local archiveTask = archiveTasks[taskIndex]
            taskIndex += 1
            local isSuccessful = extractArchiveTask archiveTask passwordSession
            if (isSuccessful) then (
                addLog ("Extracted: " + archiveTask.sourceFilePath) severityLevel:1
                archiveTasks = queueNestedArchives archiveTasks archiveTask
            ) else if (archiveTask.isTopLevel) then (
                if (archiveTask.isSkippedByUser) do isCurrentItemSkipped = true
                isTreeExtracted = false
            ) else (
                removeEmptyFolder archiveTask.targetFolderPath
            )
        )
        return (isTreeExtracted and not isCancelRequested)
    ),

    fn processArchiveContents extractionRoot archiveFilePath placementData:undefined = (
        local maxCandidate = selectMaxCandidate extractionRoot
        local isSuccessful = false
        if (maxCandidate != undefined) do isSuccessful = processModelCandidate maxCandidate extractionRoot layerSourceFilePath:archiveFilePath placementData:placementData
        if (not isSuccessful) do (
            local fallbackCandidate = selectFallbackCandidate extractionRoot
            if (fallbackCandidate != undefined) then (
                isSuccessful = processModelCandidate fallbackCandidate extractionRoot layerSourceFilePath:archiveFilePath placementData:placementData
            ) else (
                addLog ("No supported model was found in: " + extractionRoot) severityLevel:3
            )
        )
        return isSuccessful
    ),

    fn processArchiveFile archiveFilePath placementData:undefined = (
        local extractionRoot = ""
        local isNewExtractionFolder = false
        if (dropPasswordSession != undefined) do (
            local protectedArchive = findProtectedArchive dropPasswordSession archiveFilePath
            if (protectedArchive != undefined and protectedArchive.state != #unlocked) do (
                isCurrentItemSkipped = true
                return false
            )
        )
        try (
            isNewExtractionFolder = not (dotNetClass "System.IO.Directory").Exists (getExtractionRootPath archiveFilePath)
            extractionRoot = getExtractionRoot archiveFilePath
            addLog ("Archive destination: " + extractionRoot)
        ) catch (
            addLog ("Archive setup failed: " + (getCurrentException() as string)) severityLevel:3
            return false
        )
        if (not extractArchiveTree archiveFilePath extractionRoot) do (
            -- Do not leave an empty folder behind when nothing was extracted, for example after a cancelled password.
            if (isNewExtractionFolder) do removeEmptyFolder extractionRoot
            return false
        )
        return processArchiveContents extractionRoot archiveFilePath placementData:placementData
    ),

    -- A dropped folder is handled like an extracted archive: pick the model, merge or import it, and relink
    -- textures from the folder. The folder is only read; nothing in it is extracted, copied or changed.
    fn processDroppedFolder folderPath placementData:undefined = (
        local fullFolderPath = normalizeFolderPath ((dotNetClass "System.IO.Path").GetFullPath folderPath)
        local folderSourcePath = trimRight fullFolderPath "\\"
        if ((dotNetClass "System.IO.Path").GetPathRoot fullFolderPath == fullFolderPath) do (
            addLog ("A whole drive cannot be dropped. Drop the folder that holds the model: " + fullFolderPath) severityLevel:3
            return false
        )
        addLog ("Folder: " + folderSourcePath)
        local maxCandidate = selectMaxCandidate fullFolderPath
        local isSuccessful = false
        if (maxCandidate != undefined) do isSuccessful = processModelCandidate maxCandidate fullFolderPath layerSourceFilePath:folderSourcePath placementData:placementData
        if (not isSuccessful) do (
            local fallbackCandidate = selectFallbackCandidate fullFolderPath
            if (fallbackCandidate != undefined) then (
                isSuccessful = processModelCandidate fallbackCandidate fullFolderPath layerSourceFilePath:folderSourcePath placementData:placementData
            ) else if (maxCandidate == undefined) do (
                local maxFileCount = (findFilesByExtensions fullFolderPath #(".max")).count
                local archiveFilePaths = findFilesByExtensions fullFolderPath #(".zip", ".rar", ".7z")
                if (maxFileCount > 0) then (
                    addLog ("No MAX file was merged from the folder: " + folderSourcePath) severityLevel:2
                ) else if (archiveFilePaths.count > 0) then (
                    addLog ("No model was found in the folder, only archives. Drop the archive itself to extract it: " + folderSourcePath) severityLevel:3
                ) else (
                    addLog ("No supported model was found in the folder: " + folderSourcePath) severityLevel:3
                )
            )
        )
        return isSuccessful
    ),

    fn processDirectModel modelFilePath placementData:undefined = (
        local fileExtension = toLower ((dotNetClass "System.IO.Path").GetExtension modelFilePath)
        local sourceFolderPath = (dotNetClass "System.IO.Path").GetDirectoryName modelFilePath
        local candidateData = DropperSceneCandidateData sourceFilePath:modelFilePath relativeFilePath:modelFilePath fileExtension:fileExtension rendererTag:(if fileExtension == ".max" then getRendererTagFromFile modelFilePath else "other")
        if (fileExtension == ".max") do (
            candidateData = inspectMaxCandidate modelFilePath sourceFolderPath
            if (not candidateData.isCompatible) do (
                addLog (candidateData.errorMessage + ": " + modelFilePath) severityLevel:3
                return false
            )
            if (candidateData.warningMessage != "") do addLog (candidateData.warningMessage + ": " + modelFilePath) severityLevel:2
        )
        return processModelCandidate candidateData sourceFolderPath placementData:placementData
    ),

    fn convertFileCollection fileCollection = (
        local sourceFilePaths = #()
        if (fileCollection == undefined) do return sourceFilePaths
        local collectionLength = 0
        try (collectionLength = fileCollection.Length) catch (collectionLength = 0)
        if (collectionLength > 0) then (
            for collectionIndex in 0 to (collectionLength - 1) do append sourceFilePaths (fileCollection.GetValue collectionIndex as string)
        ) else (
            try (for sourceFilePath in fileCollection do append sourceFilePaths (sourceFilePath as string)) catch()
        )
        return sourceFilePaths
    ),

    fn processDroppedFiles fileCollection = (
        if (isBusy) do (
            addLog "Dropper is already processing files." severityLevel:2
            return false
        )
        local sourceFilePaths = convertFileCollection fileCollection
        if (sourceFilePaths.count == 0) do return false

        isBusy = true
        isCancelRequested = false
        local imageFilePaths = #()
        local placementData = DropperPlacementData()
        local successfulCount = 0
        local failedCount = 0
        local skippedCount = 0

        -- Protected archives are found and unlocked before anything is extracted, so at most one
        -- password window appears, at the start.
        dropPasswordSession = DropperPasswordSessionData()
        try (
            if ((scanProtectedArchives sourceFilePaths dropPasswordSession) > 0) do unlockProtectedArchives dropPasswordSession
        ) catch (
            addLog "The archive password check failed." severityLevel:3
        )

        for sourceFilePath in sourceFilePaths while (not isCancelRequested) do (
            if ((dotNetClass "System.IO.Directory").Exists sourceFilePath) then (
                local isFolderSuccessful = false
                setStatus ("Processing folder " + (dotNetClass "System.IO.Path").GetFileName (trimRight sourceFilePath "\\"))
                try (
                    isFolderSuccessful = processDroppedFolder sourceFilePath placementData:placementData
                ) catch (
                    addLog ("Folder processing failed: " + sourceFilePath + " | " + (getCurrentException() as string)) severityLevel:3
                    isFolderSuccessful = false
                )
                if (isFolderSuccessful) then successfulCount += 1 else failedCount += 1
            ) else if ((dotNetClass "System.IO.File").Exists sourceFilePath) then (
                local fileExtension = toLower ((dotNetClass "System.IO.Path").GetExtension sourceFilePath)
                local isSuccessful = false
                local isDeferredImage = false
                setStatus ("Processing " + (dotNetClass "System.IO.Path").GetFileName sourceFilePath)
                isCurrentItemSkipped = false
                try (
                    if (isArchiveExtension fileExtension) then (
                        isSuccessful = processArchiveFile sourceFilePath placementData:placementData
                    ) else if (isModelExtension fileExtension) then (
                        isSuccessful = processDirectModel sourceFilePath placementData:placementData
                    ) else if (isReadableBitmap sourceFilePath) then (
                        append imageFilePaths sourceFilePath
                        isDeferredImage = true
                    ) else (
                        addLog ("Unsupported file: " + sourceFilePath) severityLevel:2
                    )
                ) catch (
                    addLog ("Processing failed: " + sourceFilePath + " | " + getMaskedExceptionText()) severityLevel:3
                    isSuccessful = false
                )
                if (not isDeferredImage) do (
                    if (isSuccessful) then successfulCount += 1 else if (isCurrentItemSkipped) then skippedCount += 1 else failedCount += 1
                )
                isCurrentItemSkipped = false
            ) else (
                addLog ("File does not exist: " + sourceFilePath) severityLevel:2
                failedCount += 1
            )
            (dotNetClass "System.Windows.Forms.Application").DoEvents()
        )

        if (imageFilePaths.count > 0 and not isCancelRequested) do (
            setStatus "Creating image planes"
            if (createImagePlanes imageFilePaths placementData:placementData) then successfulCount += imageFilePaths.count else failedCount += imageFilePaths.count
        )

        local skippedPasswordNames = dropPasswordSession.skippedArchiveNames
        clearPasswordSession dropPasswordSession
        dropPasswordSession = undefined
        local skippedPasswordContent = ""
        if (skippedPasswordNames.count > 0) do (
            skippedPasswordContent = "Skipped password-protected archives: " + (skippedPasswordNames.count as string)
            local namesContent = ""
            for nameIndex in 1 to skippedPasswordNames.count do namesContent += (if nameIndex > 1 then ", " else "") + skippedPasswordNames[nameIndex]
            addLog (skippedPasswordContent + " (" + namesContent + ")") severityLevel:2
        )

        if (isCancelRequested) then (
            addLog "Processing was cancelled." severityLevel:2
            setStatus "Cancelled"
        ) else if (failedCount > 0) then (
            local summaryContent = "Completed: " + (successfulCount as string) + " successful, " + (failedCount as string) + " failed"
            if (skippedCount > 0) do summaryContent += ", " + (skippedCount as string) + " skipped"
            addLog summaryContent severityLevel:2
            showRandomStatusPromotion prefixContent:"Done! "
        ) else if (skippedCount > 0) then (
            addLog ("Completed: " + (successfulCount as string) + " successful, " + (skippedCount as string) + " skipped") severityLevel:2
            if (successfulCount > 0) then showRandomStatusPromotion prefixContent:"Done! " else setStatus "Skipped"
        ) else (
            addLog ("Completed: " + (successfulCount as string) + " successful") severityLevel:1
            showRandomStatusPromotion prefixContent:"Done! "
        )
        if (skippedPasswordContent != "" and not isCancelRequested) do setStatus ("Done. " + skippedPasswordContent)
        isBusy = false
        return (failedCount == 0 and not isCancelRequested)
    ),

    fn onDeferredDropTimerTick senderObject eventArgs = (
        local queuedFilePaths = deferredDropFilePaths
        try (senderObject.Stop()) catch()
        try (senderObject.Dispose()) catch()
        deferredDropTimer = undefined
        deferredDropFilePaths = #()
        if (not isClosing and queuedFilePaths.count > 0) do processDroppedFiles queuedFilePaths
        return true
    ),

    fn queueDroppedFiles fileCollection = (
        if (isBusy or deferredDropTimer != undefined) do (
            addLog "Dropper is already processing files." severityLevel:2
            return false
        )
        local sourceFilePaths = convertFileCollection fileCollection
        if (sourceFilePaths.count == 0) do return false
        deferredDropFilePaths = sourceFilePaths
        deferredDropTimer = dotNetObject "System.Windows.Forms.Timer"
        deferredDropTimer.Interval = 20
        dotNet.addEventHandler deferredDropTimer "Tick" onDeferredDropTimerTick
        deferredDropTimer.Start()
        setStatus ("Queued " + (sourceFilePaths.count as string) + " file(s)")
        local logPromotionData = getRandomPromotionData()
        addPromotionLog logPromotionData
        return true
    ),

    fn onDropPanelDragDrop senderObject dragEventArgs = (
        restartIdlePromotionTimer()
        local dataFormatsClass = dotNetClass "System.Windows.Forms.DataFormats"
        local droppedFiles = dragEventArgs.Data.GetData dataFormatsClass.FileDrop
        return queueDroppedFiles droppedFiles
    ),

    fn onDropPanelClick senderObject eventArgs = (
        restartIdlePromotionTimer()
        local fileDialog = dotNetObject "System.Windows.Forms.OpenFileDialog"
        fileDialog.Title = "Select files for Dropper"
        fileDialog.Multiselect = true
        fileDialog.Filter = "Supported files|*.zip;*.rar;*.7z;*.max;*.fbx;*.obj;*.3ds;*.iges;*.igs;*.skp;*.dwg;*.dae;*.stl;*.abc;*.dxf;*.png;*.jpg;*.jpeg;*.tif;*.tiff;*.bmp;*.gif;*.tga;*.exr;*.hdr|All files|*.*"
        if (fileDialog.ShowDialog() == (dotNetClass "System.Windows.Forms.DialogResult").OK) do (
            return processDroppedFiles fileDialog.FileNames
        )
        return false
    ),

    fn loadDropPanelImage = (
        local imageFilePath = scriptFolderPath + "assets\\drop-zone.png"
        local sourceImage = undefined
        local loadedImage = undefined
        if (not (dotNetClass "System.IO.File").Exists imageFilePath) do return undefined
        try (
            sourceImage = (dotNetClass "System.Drawing.Image").FromFile imageFilePath
            loadedImage = dotNetObject "System.Drawing.Bitmap" sourceImage
        ) catch (
            loadedImage = undefined
        )
        if (sourceImage != undefined) do try (sourceImage.Dispose()) catch()
        return loadedImage
    ),

    fn onMainFormClosing senderObject formClosingArgs = (
        if (isClosing) do return true
        isClosing = true
        isCancelRequested = true
        if (deferredDropTimer != undefined) do (
            try (deferredDropTimer.Stop()) catch()
            try (dotNet.removeEventHandler deferredDropTimer "Tick" onDeferredDropTimerTick) catch()
            try (deferredDropTimer.Dispose()) catch()
            deferredDropTimer = undefined
            deferredDropFilePaths = #()
        )
        if (updateJob != undefined) do (
            updateJob.cancelForClosedOwner()
            updateJob = undefined
        )
        if (updateRestartTimer != undefined) do (
            try (updateRestartTimer.Stop()) catch()
            try (dotNet.removeEventHandler updateRestartTimer "Tick" onUpdateRestartTimerTick) catch()
            try (updateRestartTimer.Dispose()) catch()
            updateRestartTimer = undefined
            pendingRestartEntryPath = ""
        )
        if (idlePromotionTimer != undefined) do (
            try (idlePromotionTimer.Stop()) catch()
            try (dotNet.removeEventHandler idlePromotionTimer "Tick" onIdlePromotionTimerTick) catch()
            try (idlePromotionTimer.Dispose()) catch()
            idlePromotionTimer = undefined
        )
        if (logPromotionTimer != undefined) do (
            try (logPromotionTimer.Stop()) catch()
            try (dotNet.removeEventHandler logPromotionTimer "Tick" onLogPromotionTimerTick) catch()
            try (logPromotionTimer.Dispose()) catch()
            logPromotionTimer = undefined
        )
        if (helpForm != undefined) do try (helpForm.Close()) catch()
        if (settingsForm != undefined) do try (settingsForm.Close()) catch()
        if (orientationForm != undefined) do try (orientationForm.Close()) catch()
        if (dropPanelImage != undefined) do (
            try (dropPanelImage.Dispose()) catch()
            dropPanelImage = undefined
        )
        try (rememberWindowPosition()) catch (format "Dropper: could not save window position.\n")
        enableAccelerators = true
        return true
    ),

    fn buildMainForm = (
        mainForm = dotNetObject "System.Windows.Forms.Form"
        dotNet.setLifetimeControl mainForm #mxs
        mainForm.Text = "Dropper " + versionContent
        mainForm.FormBorderStyle = (dotNetClass "System.Windows.Forms.FormBorderStyle").FixedToolWindow
        mainForm.ClientSize = dotNetObject "System.Drawing.Size" 360 275
        mainForm.MaximizeBox = false
        mainForm.MinimizeBox = false
        mainForm.ShowInTaskbar = false
        mainForm.TopMost = true
        applyFormTheme mainForm

        dropPanel = dotNetObject "System.Windows.Forms.Panel"
        dropPanel.Location = dotNetObject "System.Drawing.Point" 0 0
        dropPanel.Size = dotNetObject "System.Drawing.Size" 360 213
        dropPanel.AllowDrop = true
        dropPanel.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        dropPanel.BackColor = themeBackgroundColor()
        dropPanel.Cursor = (dotNetClass "System.Windows.Forms.Cursors").Hand
        dropPanelImage = loadDropPanelImage()
        if (dropPanelImage != undefined) do (
            dropPanel.BackgroundImage = dropPanelImage
            dropPanel.BackgroundImageLayout = (dotNetClass "System.Windows.Forms.ImageLayout").Stretch
        )
        mainForm.Controls.Add dropPanel

        statusLabel = dotNetObject "System.Windows.Forms.RichTextBox"
        statusLabel.Text = "Ready"
        statusLabel.Location = dotNetObject "System.Drawing.Point" 10 221
        statusLabel.Size = dotNetObject "System.Drawing.Size" 306 20
        statusLabel.ReadOnly = true
        statusLabel.Multiline = false
        statusLabel.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        statusLabel.ScrollBars = (dotNetClass "System.Windows.Forms.RichTextBoxScrollBars").None
        statusLabel.BackColor = themeBackgroundColor()
        statusLabel.ForeColor = themeTextColor()
        statusLabel.DetectUrls = false
        statusLabel.TabStop = false
        mainForm.Controls.Add statusLabel

        helpButton = dotNetObject "System.Windows.Forms.Button"
        helpButton.Text = "?"
        helpButton.Location = dotNetObject "System.Drawing.Point" 324 217
        helpButton.Size = dotNetObject "System.Drawing.Size" 26 25
        helpButton.TabStop = false
        applyButtonTheme helpButton
        mainForm.Controls.Add helpButton

        settingsButton = dotNetObject "System.Windows.Forms.Button"
        settingsButton.Text = "Settings"
        settingsButton.Location = dotNetObject "System.Drawing.Point" 10 245
        settingsButton.Size = dotNetObject "System.Drawing.Size" 100 25
        applyButtonTheme settingsButton
        mainForm.Controls.Add settingsButton

        logButton = dotNetObject "System.Windows.Forms.Button"
        logButton.Text = "Show Log"
        logButton.Location = dotNetObject "System.Drawing.Point" 118 245
        logButton.Size = dotNetObject "System.Drawing.Size" 232 25
        applyButtonTheme logButton
        mainForm.Controls.Add logButton

        logBorderPanel = dotNetObject "System.Windows.Forms.Panel"
        logBorderPanel.Location = dotNetObject "System.Drawing.Point" 10 281
        logBorderPanel.Size = dotNetObject "System.Drawing.Size" 340 264
        logBorderPanel.BackColor = themeInputBorderColor()
        logBorderPanel.Visible = false
        mainForm.Controls.Add logBorderPanel

        logBox = dotNetObject "System.Windows.Forms.RichTextBox"
        logBox.Location = dotNetObject "System.Drawing.Point" 1 1
        logBox.Size = dotNetObject "System.Drawing.Size" 338 262
        logBox.ReadOnly = true
        logBox.Multiline = true
        logBox.WordWrap = false
        logBox.DetectUrls = true
        logBox.ScrollBars = (dotNetClass "System.Windows.Forms.RichTextBoxScrollBars").Both
        logBox.BackColor = themeInputColor()
        logBox.ForeColor = themeTextColor()
        logBox.BorderStyle = (dotNetClass "System.Windows.Forms.BorderStyle").None
        logBox.Visible = true
        logBorderPanel.Controls.Add logBox

        dotNet.addEventHandler dropPanel "DragEnter" onDropPanelDragEnter
        dotNet.addEventHandler dropPanel "DragDrop" onDropPanelDragDrop
        dotNet.addEventHandler dropPanel "Click" onDropPanelClick
        dotNet.addEventHandler settingsButton "Click" onSettingsButtonClick
        dotNet.addEventHandler helpButton "Click" onHelpButtonClick
        dotNet.addEventHandler logButton "Click" onToggleLog
        dotNet.addEventHandler statusLabel "Click" onStatusLinkClick
        dotNet.addEventHandler logBox "LinkClicked" onLogLinkClicked
        dotNet.addEventHandler logBox "MouseUp" onLogMouseUp
        dotNet.addEventHandler mainForm "FormClosing" onMainFormClosing
        dotNet.addEventHandler mainForm "LocationChanged" onMainFormLocationChanged
        dotNet.setLifetimeControl settingsButton #dotnet
        dotNet.setLifetimeControl helpButton #dotnet

        restoreWindowPosition()
        return true
    ),

    fn showMainForm = (
        if (isMainFormVisible()) then (
            mainForm.Activate()
            return true
        )
        isCancelRequested = false
        isClosing = false
        buildMainForm()
        mainForm.Show()
        addLog ("Dropper " + versionContent + " is ready.")
        if (not canWriteSettingsFolder()) do (
            addLog ("Settings folder is not writable: " + scriptFolderPath) severityLevel:3
        )
        if (isInstalledPackageRuntime()) do startAutomaticUpdateWorker()
        idlePromotionTimer = dotNetObject "System.Windows.Forms.Timer"
        dotNet.setLifetimeControl idlePromotionTimer #mxs
        idlePromotionTimer.Interval = 10000
        dotNet.addEventHandler idlePromotionTimer "Tick" onIdlePromotionTimerTick
        idlePromotionTimer.Start()
        logPromotionTimer = dotNetObject "System.Windows.Forms.Timer"
        dotNet.setLifetimeControl logPromotionTimer #mxs
        logPromotionTimer.Interval = 60000
        dotNet.addEventHandler logPromotionTimer "Tick" onLogPromotionTimerTick
        logPromotionTimer.Start()
        return true
    ),

    fn initialize sourceEntryFilePath = (
        entryFilePath = sourceEntryFilePath
        if (entryFilePath == undefined or entryFilePath == "") do (
            throw "Dropper could not determine its script file path."
        )
        scriptFolderPath = normalizeFolderPath ((dotNetClass "System.IO.Path").GetDirectoryName entryFilePath)
        versionContent = resolvePackageVersion()
        iniFilePath = scriptFolderPath + "Dropper.ini"
        loadSettings()
        if (not (dotNetClass "System.IO.File").Exists iniFilePath) do (
            if (not saveSettings()) do (
                throw ("Dropper cannot create settings beside the installed script: " + iniFilePath)
            )
        )
        showMainForm()
        return true
    )
)

try (
    local isDropperAlreadyOpen = false
    if (dropperApp != undefined) do (
        try (isDropperAlreadyOpen = dropperApp.isMainFormVisible()) catch (isDropperAlreadyOpen = false)
    )
    if (isDropperAlreadyOpen) do (
        try (dropperApp.mainForm.Close()) catch()
    )
    local dropperEntryFilePath = getThisScriptFileName()
    dropperApp = DropperAppManager()
    dropperApp.initialize dropperEntryFilePath
) catch (
    messageBox ("Dropper could not start:\n" + (getCurrentException() as string)) title:"Dropper"
)

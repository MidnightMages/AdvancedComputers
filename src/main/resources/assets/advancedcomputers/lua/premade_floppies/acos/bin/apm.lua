local internet = assert(components:getFirst("internet"), "failed to get internet component")
assert(internet.isHttpEnabled, "apm requires internet access, but http is disabled serverwide")
assert(internet.isConnectedToWan, "apm requires internet access, but this computer does not seem to be connected to a WAN router")
local fs = require("filesystem")

local apmDataDir = "/etc/apm"

---@class ApmPackage
---@field name string
---@field version string

---@class LocalApmPackage_InstalledFile
---@field path string

---@class LocalApmPackage : ApmPackage
---@field installedAsDependency boolean -- indicates that this package was not installed because the user requested it but as a dependency
---@field installedFiles LocalApmPackage_InstalledFile[]

local FILE_UPDATE_TYPE = {
    UpdateAndRestoreAlways = 0, -- the default type
    UpdateIfUnchanged = 1,
    OnlyInstallInitially = 2,
}

local function parseSingleKvFileWithUniqueKeys(text)
    local rv = {}
    for line in string.gmatch(text, "[^\r\n]+") do
        line = string.trim(line)
        if #line > 0 then -- ignore empty lines
            local splitted = string.split(line, ":", 2)
            for i = 1, #splitted do splitted[i] = string.trim(splitted[i]) end -- trim key and value
            local key = splitted[1]; local value = splitted[2];
            assert(not rv[key], ("key %s already exists in rv??"):format(key))
            rv[key] = value
        end
    end
    return rv
end

local function parsePackageList(packageListText)
    local currentProperties = {}

    ---@type ApmPackage[]
    local builtPackages = {}
    local function checkPopPackage()
        if next(currentProperties) then
            local nameAndVersion = string.split(assert(currentProperties["Package"]), ":")
            local packageName = string.trim(nameAndVersion[1])
            local packageVersion = string.trim(nameAndVersion[2])

            ---@type ApmPackage
            local newPackage = {
                name = packageName,
                version = packageVersion,
            }
            for key, value in pairs(currentProperties) do -- copy extra keys
                if key ~= "Package" then newPackage[key] = value end
            end
            table.insert(builtPackages, newPackage)

            currentProperties = {}
        end
    end

    for line in string.gmatch(packageListText, "[^\r\n]+") do
        line = string.trim(line)
        if #line > 0 then -- ignore empty lines
            local splitted = string.split(line, ":", 2)
            for i = 1, #splitted do splitted[i] = string.trim(splitted[i]) end -- trim key and value
            local key = splitted[1]; local value = splitted[2];
            if key == "Package" then -- might be the start of a new package, which means we need to reset currentProperties and build a package from it
                checkPopPackage()
            end

            assert(not currentProperties[key], ("key %s already exists in package??"):format(key))
            currentProperties[key] = value
        end
    end
    checkPopPackage() -- pop the final one

    return builtPackages
end

-- wraps a string and makes it look like a file handle so that we can use the int-string read helpers easily
local function createVirtualFilehandle(backingArray)
    local nextBytePtr = 1
    return {
        read = function(self, wantedReadAmount)
            wantedReadAmount = wantedReadAmount or -1
            assert(type(wantedReadAmount)=="number", "expected wantedReadAmount to be number or nil")
            assert(nextBytePtr <= #backingArray, "ran out of data and still called read :C")
            local maxReadAmount = #backingArray-nextBytePtr+1
            --print("min:",tostring(wantedReadAmount), tostring(maxReadAmount))
            local actualReadAmount = math.min(wantedReadAmount,maxReadAmount)
            if wantedReadAmount == -1 then actualReadAmount = maxReadAmount end
            local rv = table.move(backingArray,nextBytePtr, nextBytePtr+actualReadAmount-1, 1, {})
            nextBytePtr = nextBytePtr + actualReadAmount
            return rv
        end
    }
end

local function sendHttpRequestAssertSuccess(...)
    local resp = internet:sendHttpRequest(...)
    assert(resp:getStatusCode()//100 == 2, "non 2xx status code when processing http request :(")
    return resp:getResponseBody()
end
local function sendHttpRequestAssertSuccessBinary(...)
    local resp = internet:sendHttpRequest(...)
    assert(resp:getStatusCode()//100 == 2, "non 2xx status code when processing http request :(")
    return resp:getResponseBodyBytes()
end

---comment
---@param a string
---@param b string
---@return boolean
local function isVersionGreaterThan(a, b)
    local splittedA = string.split(a, ".")
    local splittedB = string.split(b, ".")
    assert(#splittedA == #splittedB)
    for i = 1, #splittedA do
        local numA = assert(tonumber(splittedA[i]), "unparsable version A")
        local numB = assert(tonumber(splittedB[i]), "unparsable version B")
        if numA > numB then return true end -- definitely greater at this point
    end
    return false -- equal or less
end

local function getAndParseOnlinePackageLists()
    ---@type ApmPackage[]
    local rv = {}

    ---@type table<string,ApmPackage>
    local rv_packages_marked_as_latest = {} -- key: packageName, value: packageObject

    local sourcesFiles = fs:list("/etc/apm/sources")
    for _, sourceFileName in ipairs(sourcesFiles) do
        sourceFileName =  "/etc/apm/sources/" .. sourceFileName
        local sourceText = fs:readAllText(sourceFileName)
        local kvs = parseSingleKvFileWithUniqueKeys(sourceText)
        assert(kvs["URL"] and kvs["Suites"] and kvs["Channels"], "one key of URL Suites or Channels was missing in file "..(sourceFileName))

        local baseUrl = kvs["URL"]:trimRight("/")
        for suite in string.gmatch(kvs["Suites"], "%w+") do
            suite = string.trim(suite) if #suite > 0 then
                for channel in string.gmatch(kvs["Channels"], "%w+") do
                    channel = string.trim(channel) if #channel > 0 then
                        local packageChannelUrl = ("%s/%s/%s"):format(baseUrl,suite,channel)
                        print(("Checking %s"):format(packageChannelUrl))

                        local currPkgs = parsePackageList(sendHttpRequestAssertSuccess(("%s/packages.txt"):format(packageChannelUrl:trimRight("/")), "GET"))
                        for _, value in ipairs(currPkgs) do
                            value["__apm_package_channel_url"] = packageChannelUrl
                            table.insert(rv, value)
                            if value.IsLatestVersionInHere == "true" then
                                local existingLatest = rv_packages_marked_as_latest[value.name]
                                if existingLatest == nil then -- no previous latest version --> this is a first latest one
                                    rv_packages_marked_as_latest[value.name] = value
                                else 
                                    if isVersionGreaterThan(value.version, existingLatest.version) then -- if new one is later than the existing one
                                        existingLatest.IsLatestVersionInHere = "false"
                                        rv_packages_marked_as_latest[value.name] = value
                                    else -- if the existing one is still later
                                        value.IsLatestVersionInHere = "false"
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return rv
end

local function getAndParseCurrentlyInstalledPackageList()
    if not fs:directoryExists(apmDataDir) then
        fs:makeDirectory(apmDataDir)
    end
    
    local installedPackagesListPath = apmDataDir.."/installed.txt"
    if not fs:fileExists(installedPackagesListPath) then fs:writeAllText(installedPackagesListPath, "") end
    local installedPackageContent = fs:readAllText(installedPackagesListPath)

    ---@type LocalApmPackage[]
    local rv = parsePackageList(installedPackageContent)
    for _, pkg in ipairs(rv) do
        if not pkg.installedFiles or #(string.trim(pkg.installedFiles)) == 0 then
            pkg.installedFiles = {}
        else
            local splitted = string.split(pkg.installedFiles, ";")
            ---@type LocalApmPackage_InstalledFile[]
            local tbl = {}
            for key, value in ipairs(splitted) do
                ---@type LocalApmPackage_InstalledFile
                local installedFile = {
                    path = value
                }
                table.insert(tbl, installedFile)
            end
            pkg.installedFiles = tbl
        end
    end

    return rv
end

---@type LocalApmPackage[]
local currentlyInstalledPackages = getAndParseCurrentlyInstalledPackageList()

---comment
---@param a string
---@param b string
---@return boolean
local function stringCompare(a,b)-- return true if a<b
    for i = 1, math.min(#a,#b) do
        local chrA = string.byte(a,i,i)
        local chrB = string.byte(b,i,i)
        if chrA ~= chrB then
            return chrA < chrB
        end
    end
    return #a < #b
end

local function saveInstalledPackagesList()
    if not fs:directoryExists(apmDataDir) then
        fs:makeDirectory(apmDataDir)
    end
    
    local text = ""
    table.sort(currentlyInstalledPackages, function(a, b) return stringCompare(a.name, b.name) end)
    for _, pkg in ipairs(currentlyInstalledPackages) do
        local lines = {}
        for key, value in pairs(pkg) do
            if key ~= "Package" and key ~= "installedFiles" then
                table.insert(lines, ("%s: %s"):format(key,value))
            end
        end

        if type(pkg.installedFiles) == "table" then
            local serializedInstalledFiles = {}
            for index, value in ipairs(pkg.installedFiles) do
                table.insert(serializedInstalledFiles, value.path)
            end
            table.insert(lines, "installedFiles: "..table.concat(serializedInstalledFiles,";"))
        end

        text = text .. ((
            "Package: %s: %s\n"..
            "%s\n\n"
        ):format(pkg.name, pkg.version, table.concat(lines, "\n")))
    end

    local installedPackagesListPath = apmDataDir.."/installed.txt"
    fs:writeAllText(installedPackagesListPath, text)
end

local _allAvailablePackages = nil
local function allAvailablePackages_getter()
    if not _allAvailablePackages then
        _allAvailablePackages = getAndParseOnlinePackageLists()
        --[[print("All latest packages:")
        for _,pkg in ipairs(_allAvailablePackages) do
            if pkg.IsLatestVersionInHere == "true" then
                print(pkg.name ..": "..pkg.version)
            end
        end]]
    end
    
    return _allAvailablePackages
end

local function readIntegerFromFileHandle(filehandle, byteCount)
    local byteTable = filehandle:read(byteCount)
    assert(#byteTable == byteCount, ("actual: %s, expected: %s"):format(#byteTable, byteCount))
    local rv = 0
    for i = byteCount, 1, -1 do
        rv = rv * 256 + byteTable[i] -- read in reverse as we need little endian
        --print(byteTable[i])
    end
    return rv
end

local function readIntegerLengthByteArrayFromFileHandle(filehandle, stringLengthByteCount)
    local len = readIntegerFromFileHandle(filehandle, stringLengthByteCount)
    local rv = filehandle:read(len)
    assert(#rv == len, ("not enough data left %s vs. %s"):format(#rv, len))
    return rv
end

local function readIntegerLengthStringFromFileHandle(filehandle, stringLengthByteCount)
    return string.char(table.unpack(readIntegerLengthByteArrayFromFileHandle(filehandle, stringLengthByteCount)))
end

---@param wantedPackages string[]
local function install(wantedPackages) -- like apt update + apt install
    -- TODO refuse downgrades
    -- grab the online package list
    -- to wantedPackages add all dependencies    
    -- from this extract the packages that need to be newly installed (i.e the ones wanted, and not installed already, or with an unsatisfactory version)
    ---@type ApmPackage[]
    local actualPackagesToInstallOrUpdate = {}
    ---@type string[]
    local packagesToProcess = {table.unpack(wantedPackages)}
    local wantedPackages_lookup = {}
    for _, value in ipairs(wantedPackages) do wantedPackages_lookup[value] = true end
    while #packagesToProcess > 0 do
        local toProcessNow = table.remove(packagesToProcess)
        print(("Checking requested package %s"):format(toProcessNow))
        local metaInfo = {}
        local latestAvailableVersion = nil
        for _, pkg in ipairs(allAvailablePackages_getter()) do
            if pkg.name == toProcessNow and pkg.IsLatestVersionInHere == "true" then
                latestAvailableVersion = pkg
                break
            end
        end
        assert(latestAvailableVersion ~= nil, ("requested package '%s' was not found in any package source"):format(toProcessNow))
        local locallyInstalledVersion = nil
        for _, localPkg in ipairs(currentlyInstalledPackages) do
            if localPkg.name == toProcessNow then
                locallyInstalledVersion = localPkg
                metaInfo["__apm_isUpgrade"] = true
                metaInfo["__apm_existing_local_package"] = locallyInstalledVersion
                break
            end
        end
        metaInfo["__apm_installedAsDependency"] = not wantedPackages_lookup[toProcessNow]
        if (locallyInstalledVersion == nil) or (latestAvailableVersion.version ~= locallyInstalledVersion.version) then -- if we need to install or update
            -- add all dependency packages to packagesToProcess and indicate that this package was installed as a dependency via installedAsDependency=true
            table.insert(actualPackagesToInstallOrUpdate, setmetatable(latestAvailableVersion, {__index=metaInfo}))
        elseif latestAvailableVersion.version == locallyInstalledVersion.version then
            print(("Package '%s' is already on the latest version."):format(toProcessNow))
        end
    end


    if not next(actualPackagesToInstallOrUpdate) then
        print("Nothing to do.")
        return
    end

    -- TODO maybe sort actualPackagesToInstallOrUpdate such that we install dependencies first

    -- download all the acpkg files that we need
    local tempDownloadFolder = apmDataDir .. "/tempDownload"
    if fs:directoryExists(tempDownloadFolder) then fs:delete(tempDownloadFolder) end
    fs:makeDirectory(tempDownloadFolder)

    local localFilenamesToInstall = {}
    for _, pkg in ipairs(actualPackagesToInstallOrUpdate) do
        local packageFilename = ("%s-%s.acpkg"):format(pkg.name, pkg.version)
        assert(pkg["__apm_package_channel_url"] ~= nil, "somehow __apm_package_channel_url wasnt set?")
        local content = sendHttpRequestAssertSuccessBinary(("%s/packages/%s"):format(pkg.__apm_package_channel_url, packageFilename))
        -- TODO compute sha256 hash and make sure it matches pkg.PackageHash

        local localFilename = ("%s/tempDownload/%s"):format(apmDataDir,packageFilename)
        localFilenamesToInstall[pkg] = localFilename
        fs:writeAllBytes(localFilename, content)
    end

    -- for each package:
    for _, toUpdateOrInstall in ipairs(actualPackagesToInstallOrUpdate) do
        local isUpgrade = toUpdateOrInstall["__apm_isUpgrade"] == true
        if isUpgrade then
            print(("Upgrading %s:%s to new version %s"):format(
                toUpdateOrInstall.name, 
                assert(toUpdateOrInstall.__apm_existing_local_package, "should provably be present").version, 
                toUpdateOrInstall.version)
            )
        else
            print(("Installing %s:%s"):format(toUpdateOrInstall.name, toUpdateOrInstall.version))
        end
        local srcFilename = localFilenamesToInstall[toUpdateOrInstall]
        local f = fs:open(srcFilename, "rb")
        local pkg_nameStr = readIntegerLengthStringFromFileHandle(f, 2)
        assert(pkg_nameStr == toUpdateOrInstall.name, ("a: %s, b: %s"):format(pkg_nameStr, toUpdateOrInstall.name))
        local pkg_versionStr = readIntegerLengthStringFromFileHandle(f, 2)
        local pkg_requirementsStr = readIntegerLengthStringFromFileHandle(f, 2)
        local pkg_descriptionStr = readIntegerLengthStringFromFileHandle(f, 2)
        local pkg_fileCount = readIntegerFromFileHandle(f, 4)
        local containedFiles = {}
        -- open the acpkg file
        for i = 1, pkg_fileCount do
            --print("file:"..tostring(i))
            local serializedFile = readIntegerLengthByteArrayFromFileHandle(f, 4)
            local fakeF = createVirtualFilehandle(serializedFile)
            local fileUpdateType = readIntegerFromFileHandle(fakeF, 1)
            local filePath = readIntegerLengthStringFromFileHandle(fakeF, 2)
            local fileContents = readIntegerLengthByteArrayFromFileHandle(fakeF, 4)
            local fileHash = fakeF.read(-1)
            -- TODO validate hash
            
            assert(containedFiles[filePath] == nil, "file '"..filePath.."' was defined twice in package")
            containedFiles[filePath] = {
                fileUpdateType = fileUpdateType,
                fileContents = fileContents,
            }
        end
        f:close()
        f = nil

        -- if this is an upgrade, look at the old files and remove all removed files. 
        if isUpgrade then
            ---@type LocalApmPackage
            local installedPkg = nil
            for _, localPkg in ipairs(currentlyInstalledPackages) do
                if localPkg.name == pkg_nameStr then
                    installedPkg = localPkg
                    break
                end
            end
            assert(installedPkg, "couldnt find installed package??")
            for _, instFile in ipairs(installedPkg.installedFiles) do
                local doRemove = containedFiles[instFile] == nil
                if doRemove then
                    print("deleting "..instFile.path)
                    fs:delete(instFile.path)
                end
            end
        end
        
        ---@type LocalApmPackage_InstalledFile[]
        local installedFilePathsToRemember = {}
        -- in any case, create all the files listed in the acpkg file and possibly in the future run the post-install lua script
        for filePath, fileData in pairs(containedFiles) do
            assert(string.sub(filePath,1,1) == "/", "path must start with a slash")
            
            -- handle FileUpdateType. Throw an error if an unknown file-flag is used.
            local updateType = fileData.fileUpdateType
            local writeNewFile = false
            if updateType == FILE_UPDATE_TYPE.UpdateAndRestoreAlways then
                writeNewFile = true
            elseif updateType == FILE_UPDATE_TYPE.OnlyInstallInitially then
                writeNewFile = not isUpgrade
            elseif updateType == FILE_UPDATE_TYPE.UpdateIfUnchanged then
                writeNewFile = true -- TODO check if the old file was modified by storing the hash and comparing it
            else
                error(("file update type with id %s is unhandled"):format(updateType))
            end

            if writeNewFile then
                -- create parent folders if needed
                local pathSegments = string.split(string.sub(filePath,2), "/")
                local currFolderPath = ""
                for i = 1, #pathSegments-1 do
                    currFolderPath = currFolderPath .. "/" .. pathSegments[i]
                    print("checking and maybe creating folder "..currFolderPath)
                    if not fs:directoryExists(currFolderPath) then fs:makeDirectory(currFolderPath) end
                end

                -- write actual file
                fs:writeAllBytes(filePath, fileData.fileContents)
                ---@type LocalApmPackage_InstalledFile
                local installedFileToRemember = {
                    path = filePath
                }
                table.insert(installedFilePathsToRemember, installedFileToRemember)
            end
        end

        local indexToSet = nil
        for index, value in ipairs(currentlyInstalledPackages) do
            if value.name == toUpdateOrInstall.name then
                indexToSet = index
                break
            end
        end
        assert((indexToSet == nil) == (isUpgrade == false), ("is nil? %s, is upgrade? %s"):format(indexToSet, isUpgrade))
        indexToSet = indexToSet or (#currentlyInstalledPackages + 1)

        -- write metadata so we know which files we have installed for next time we upgrade this package
        ---@type LocalApmPackage
        local lpkg = {
            name = pkg_nameStr,
            version = pkg_versionStr,
            installedAsDependency = toUpdateOrInstall["__apm_installedAsDependency"],
            installedFiles = installedFilePathsToRemember,
        }
        currentlyInstalledPackages[indexToSet] = lpkg
    end

    saveInstalledPackagesList()
    fs:delete(tempDownloadFolder)
end

local function update() -- like apt update + apt upgrade
    -- get the list of currently wanted packages that are already installed (excluding dependencies)
    -- grab the online package list
    -- set ToUpdate = {}
    -- for each locally wanted package:
        -- get the current latest package version in the package list for the current package. If this version differs from what we have, add it to "ToUpdate"

    -- run install(ToUpdate), or maybe factor out a common body
    local toUpdate = {}
    for _, installedPkg in ipairs(currentlyInstalledPackages) do
        for _, availablePkg in ipairs(allAvailablePackages_getter()) do
            ---@diagnostic disable-next-line: undefined-field
            if availablePkg.IsLatestVersionInHere == "true" and availablePkg.name == installedPkg.name then
                if availablePkg.version ~= installedPkg.version then
                    if isVersionGreaterThan(availablePkg.version, installedPkg.version) then
                        table.insert(toUpdate, installedPkg.name)
                    else
                        print(("WARNING: Refusing to downgrade locally installed package %s:%s to new latest version %s.")
                            :format(installedPkg.name, installedPkg.version, availablePkg.version)
                        )
                    end
                end
                break
            end
        end
    end
    if #toUpdate > 0 then
        print(("Need to update %s package(s): %s"):format(#toUpdate, table.concat(toUpdate, " ")))
        install(toUpdate)
    else
        print("Already up-to-date.")
    end
end

---@param unwantedPackages string[]
local function remove(unwantedPackages) -- like apt remove
    -- assert that it is installed
    for _, packageName in ipairs(unwantedPackages) do
        ---@type LocalApmPackage
        local instPkg = nil
        local instPkgIdx = nil
        for idx, value in ipairs(currentlyInstalledPackages) do
            if value.name == packageName then instPkgIdx = idx; instPkg = value; break end
        end
        if instPkgIdx == nil then
            print(("Error: Couldnt find package %s. Seemingly it is not installed"):format(packageName))
            return
        end

        
        -- delete all files listed in the package info; probably also delete configuration files. Also delete modified files.  
        for _, file in ipairs(instPkg.installedFiles) do 
            -- TODO a package can have dependencies, we should probably uninstall dependencies that are no longer used
            -- TODO what happens if a dependency is autoinstalled and then we call install() and install that dependency. We should mark it as installed regularly, even if the version is already correct.
            -- Similarly, what happens if we uninstall it specifically but its still in use as a dependency
            
            print(("attempting to delete '%s'"):format(file.path))
            if fs:fileExists(file.path) then
                fs:delete(file.path)
            end

            -- run up the directory tree and remove all empty directories
            local splitted = string.split(file.path, "/")
            local parentDirs = table.pack(table.unpack(splitted, 1,#splitted-1))
            for i = #parentDirs, 2, -1 do -- take all paths (1:i) for all possible i
                local currPath = table.concat(parentDirs,"/",1,i)
                if currPath ~= "" then -- to exclude the root folder that will show up as an empty string
                    print(("checking path %s"):format(currPath))
                    assert(fs:directoryExists(currPath), ("somehow the parent directory '%s' does not exist?"):format(currPath))
                    if next(fs:list(currPath)) == nil then -- if empty
                        print(("Removing empty directory '%s'."):format(currPath))
                        fs:delete(currPath) -- remove the empty directory
                    end
                end
            end

            -- while true do
            --     local splitted = string.split(dir,'/')
            --     if #splitted < 2 then break end
            --     dir = splitted[#splitted]
            --     if dir ~= "/" then -- if not root                
            --         print("listing...")
            --         if next(fs:list(dir)) == nil then -- if empty
            --             print(("Removing empty directory '%s'."):format(dir))
            --             fs:delete(dir) -- remove the empty directory
            --         end
            --     end
            -- end
        end

        -- remove it from the list of packages
        table.remove(currentlyInstalledPackages, instPkgIdx)
    end

    -- save the new package list
    saveInstalledPackagesList()
end

---@param _searchString string
local function search(_searchString)
    local searchString = string.trim(string.lower(_searchString))
    local foundPackages = {}
    for _, pkg in ipairs(allAvailablePackages_getter()) do
        if pkg.IsLatestVersionInHere == "true" and ( -- if latest
                (string.find(string.lower(pkg.name), searchString, 1, true) ~= nil) or (string.find(string.lower(pkg.Description), searchString, 1, true) ~= nil) -- if name or description matches
            ) then
            table.insert(foundPackages, pkg)
        end
    end
    if #foundPackages == 0 then
        print("No matches found.")
    else
        local function uppercaseMatchesCaseInsensitive(text, searchString_, transformationFunc)
            local startIdx = 1
            local replaced = ""
            while true do
                local s, e = string.find(string.lower(text), string.lower(searchString_), startIdx)
                if e == nil then
                    replaced = replaced..string.sub(text,startIdx)
                    break
                end
                assert(s, "provable as e!=nil should imply s!=nil")
                replaced = replaced..string.sub(text,startIdx,s-1)..transformationFunc(string.sub(text,s,e))
                startIdx = e+1
            end
            return replaced
        end

        print("Found matches:")
        for _, pkg in ipairs(foundPackages) do
            print(("%s:%s: %s"):format(pkg.name, pkg.version, uppercaseMatchesCaseInsensitive(pkg.Description, searchString, string.upper)))
        end
    end
end

-- for the initial setup, tell apm which package versions are already installed on the system, and just install those ones again, while ignoring that the destination files already exist.
-- though, cleaner would be to just generate the metadata and maybe omit some filehashes or some info thats not absolutely necessary

local argstring = table.concat(table.pack(...)," ")
local splitted = string.split(argstring, " ")
for i = #splitted, 1, -1 do -- trim and remove empty entries
    splitted[i] = string.trim(splitted[i])
    if #splitted[i] == 0 then table.remove(splitted, i) end
end
local operation = splitted[1]
if operation == "install" then
    install(table.pack(select(2,table.unpack(splitted))))
elseif operation == "remove" then
    remove(table.pack(select(2,table.unpack(splitted))))
elseif operation == "upgrade" then
    update()
elseif operation == "search" then
    search(table.concat(splitted, " ", 2))
else
    print(([=[Error: Unsupported operation '%s'. Usage: 
Install or update one or more packages
    apm install <packageName> [packageName ...]
Update all packages:
    apm upgrade
Remove one or more packages:
    apm remove <packageName> [packageName ...]
Search for packages:
    apm search <case insensitive search string>]=]):format(operation))
end

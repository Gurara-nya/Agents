#include "host_controls.h"
#include <shellapi.h>
#include <shobjidl.h>
#include <wincred.h>
#include <wrl/client.h>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using Microsoft::WRL::ComPtr;

static std::wstring Wide(const std::string& value) {
  int count = MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), nullptr, 0);
  std::wstring text(count, L'\0');
  if (count) MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), text.data(), count);
  return text;
}

static std::string Narrow(PWSTR path) {
  int count = WideCharToMultiByte(CP_UTF8, 0, path, -1, nullptr, 0, nullptr, nullptr);
  if (count <= 1) return "";
  std::string utf8(count, '\0');
  WideCharToMultiByte(CP_UTF8, 0, path, -1, utf8.data(), count, nullptr, nullptr);
  utf8.resize(count - 1);
  return utf8;
}

static bool ReadClipboardDibAsBmp(HWND window, std::vector<uint8_t>* out_bmp) {
  if (!IsClipboardFormatAvailable(CF_DIB)) return false;
  if (!OpenClipboard(window)) return false;
  bool ok = false;
  HANDLE hData = GetClipboardData(CF_DIB);
  if (hData) {
    const SIZE_T dib_size = GlobalSize(hData);
    const void* raw = GlobalLock(hData);
    if (raw && dib_size >= sizeof(BITMAPINFOHEADER)) {
      BITMAPINFOHEADER bih{};
      std::memcpy(&bih, raw, sizeof(BITMAPINFOHEADER));
      uint32_t header_size = bih.biSize;
      if (header_size >= sizeof(BITMAPINFOHEADER) && header_size <= dib_size) {
        uint32_t palette_bytes = 0;
        if (bih.biBitCount <= 8) {
          uint32_t colors = bih.biClrUsed ? bih.biClrUsed : (1u << bih.biBitCount);
          palette_bytes = colors * static_cast<uint32_t>(sizeof(RGBQUAD));
        } else if (bih.biCompression == BI_BITFIELDS && header_size == sizeof(BITMAPINFOHEADER)) {
          palette_bytes = 3u * static_cast<uint32_t>(sizeof(DWORD));
        }
        BITMAPFILEHEADER bfh{};
        bfh.bfType = 0x4D42;  // 'BM'
        bfh.bfSize = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + dib_size);
        bfh.bfOffBits = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + header_size + palette_bytes);
        out_bmp->resize(sizeof(BITMAPFILEHEADER) + dib_size);
        std::memcpy(out_bmp->data(), &bfh, sizeof(BITMAPFILEHEADER));
        std::memcpy(out_bmp->data() + sizeof(BITMAPFILEHEADER), raw, dib_size);
        ok = true;
      }
    }
    if (raw) GlobalUnlock(hData);
  }
  CloseClipboard();
  return ok;
}

bool HandleHostControl(HWND window, const flutter::MethodCall<EncodableValue>& call,
                       flutter::MethodResult<EncodableValue>* result) {
  const auto& method = call.method_name();
  if (method == "pickDirectory") {
    ComPtr<IFileOpenDialog> dialog;
    HRESULT hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
    DWORD options = 0;
    if (SUCCEEDED(hr)) hr = dialog->GetOptions(&options);
    if (SUCCEEDED(hr)) hr = dialog->SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM);
    if (SUCCEEDED(hr)) hr = dialog->Show(window);
    if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) { result->Success(); return true; }
    ComPtr<IShellItem> item;
    PWSTR path = nullptr;
    if (SUCCEEDED(hr)) hr = dialog->GetResult(&item);
    if (SUCCEEDED(hr)) hr = item->GetDisplayName(SIGDN_FILESYSPATH, &path);
    if (FAILED(hr)) { result->Error("folder", "Cannot open the Windows folder picker"); return true; }
    std::string utf8 = Narrow(path);
    CoTaskMemFree(path);
    result->Success(EncodableValue(utf8));
    return true;
  }
  if (method == "pickFiles") {
    ComPtr<IFileOpenDialog> dialog;
    HRESULT hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
    DWORD options = 0;
    if (SUCCEEDED(hr)) hr = dialog->GetOptions(&options);
    if (SUCCEEDED(hr)) hr = dialog->SetOptions(options | FOS_ALLOWMULTISELECT | FOS_FORCEFILESYSTEM | FOS_FILEMUSTEXIST);
    if (SUCCEEDED(hr)) hr = dialog->Show(window);
    if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) { result->Success(); return true; }
    ComPtr<IShellItemArray> items;
    DWORD count = 0;
    if (SUCCEEDED(hr)) hr = dialog->GetResults(&items);
    if (SUCCEEDED(hr)) hr = items->GetCount(&count);
    if (FAILED(hr)) { result->Error("files", "Cannot open the Windows file picker"); return true; }
    EncodableList out;
    out.reserve(count);
    for (DWORD i = 0; i < count; ++i) {
      ComPtr<IShellItem> item;
      PWSTR path = nullptr;
      if (SUCCEEDED(items->GetItemAt(i, &item)) && SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path))) {
        out.emplace_back(Narrow(path));
        CoTaskMemFree(path);
      }
    }
    result->Success(EncodableValue(out));
    return true;
  }
  if (method == "readClipboardImage") {
    std::vector<uint8_t> bmp;
    if (!ReadClipboardDibAsBmp(window, &bmp) || bmp.empty()) {
      result->Success();
      return true;
    }
    result->Success(EncodableValue(bmp));
    return true;
  }
  if (method == "saveFile") {
    std::wstring default_name;
    if (const auto* map = std::get_if<EncodableMap>(call.arguments())) {
      const auto it = map->find(EncodableValue("filename"));
      if (it != map->end()) {
        if (const auto* val = std::get_if<std::string>(&it->second)) {
          default_name = Wide(*val);
        }
      }
    }
    ComPtr<IFileSaveDialog> dialog;
    HRESULT hr = CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
    DWORD options = 0;
    if (SUCCEEDED(hr)) hr = dialog->GetOptions(&options);
    if (SUCCEEDED(hr)) hr = dialog->SetOptions(options | FOS_OVERWRITEPROMPT | FOS_FORCEFILESYSTEM);
    if (SUCCEEDED(hr) && !default_name.empty()) hr = dialog->SetFileName(default_name.c_str());
    if (SUCCEEDED(hr)) hr = dialog->Show(window);
    if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) { result->Success(); return true; }
    ComPtr<IShellItem> item;
    PWSTR path = nullptr;
    if (SUCCEEDED(hr)) hr = dialog->GetResult(&item);
    if (SUCCEEDED(hr)) hr = item->GetDisplayName(SIGDN_FILESYSPATH, &path);
    if (FAILED(hr)) { result->Error("save", "Cannot open the Windows save file dialog"); return true; }
    std::string utf8 = Narrow(path);
    CoTaskMemFree(path);
    result->Success(EncodableValue(utf8));
    return true;
  }
  if (method == "openUrl") {
    const auto* args = std::get_if<EncodableMap>(call.arguments());
    const std::string* url = nullptr;
    if (args) {
      const auto it = args->find(EncodableValue("url"));
      if (it != args->end()) url = std::get_if<std::string>(&it->second);
    }
    if (!url || (url->rfind("https://", 0) != 0 && url->rfind("http://", 0) != 0) ||
        url->find_first_of("\r\n") != std::string::npos || url->find('\0') != std::string::npos) {
      result->Success(EncodableValue(false));
      return true;
    }
    const auto address = Wide(*url);
    const auto outcome = ShellExecuteW(window, L"open", address.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
    result->Success(EncodableValue(reinterpret_cast<INT_PTR>(outcome) > 32));
    return true;
  }
  if (method == "revealLocalPath") {
    const auto* map = std::get_if<EncodableMap>(call.arguments());
    if (!map || !map->count(EncodableValue("path"))) {
      result->Error("args", "Missing path");
      return true;
    }
    std::wstring target = Wide(std::get<std::string>(map->at(EncodableValue("path"))));
    std::wstring param = L"/select,\"" + target + L"\"";
    ShellExecuteW(window, L"open", L"explorer.exe", param.c_str(), nullptr, SW_SHOWNORMAL);
    result->Success(EncodableValue(true));
    return true;
  }
  if (method != "loadDeviceToken" && method != "saveDeviceToken" && method != "forgetDeviceToken") return false;
  const auto* map = std::get_if<EncodableMap>(call.arguments());
  if (!map || !map->count(EncodableValue("host"))) { result->Error("args", "Missing host"); return true; }
  std::wstring name = L"AgentsHost:" + Wide(std::get<std::string>(map->at(EncodableValue("host"))));
  if (method == "loadDeviceToken") {
    PCREDENTIALW entry = nullptr;
    if (CredReadW(name.c_str(), CRED_TYPE_GENERIC, 0, &entry)) {
      std::string value(reinterpret_cast<char*>(entry->CredentialBlob), entry->CredentialBlobSize);
      CredFree(entry);
      result->Success(EncodableValue(value));
    } else if (GetLastError() == ERROR_NOT_FOUND) result->Success();
    else result->Error("credentials", "Windows Credential Manager read failed");
  } else if (method == "forgetDeviceToken") {
    CredDeleteW(name.c_str(), CRED_TYPE_GENERIC, 0);
    result->Success();
  } else {
    const auto& value = std::get<std::string>(map->at(EncodableValue("token")));
    CREDENTIALW entry{};
    entry.Type = CRED_TYPE_GENERIC;
    entry.TargetName = name.data();
    entry.Persist = CRED_PERSIST_LOCAL_MACHINE;
    entry.CredentialBlobSize = static_cast<DWORD>(value.size());
    entry.CredentialBlob = reinterpret_cast<LPBYTE>(const_cast<char*>(value.data()));
    if (CredWriteW(&entry, 0)) result->Success();
    else result->Error("credentials", "Windows Credential Manager write failed");
  }
  return true;
}

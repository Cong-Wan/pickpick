// version: 1.0
// author: wilbur
// decription: 用 WIC 解码 PNG 等静图，不替代 JPEG 失败

#include <objbase.h>
#include <wincodec.h>
#include <shlwapi.h>

#include <cstdint>
#include <cstdlib>
#include <new>

namespace {

template <typename T>
struct ComPtr {
    T* pointer = nullptr;
    ~ComPtr() {
        if (pointer != nullptr) {
            pointer->Release();
        }
    }
    T** out() { return &pointer; }
    T* get() const { return pointer; }
};

struct ComApartment {
    HRESULT result;
    ComApartment() : result(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
    ~ComApartment() {
        if (SUCCEEDED(result)) {
            CoUninitialize();
        }
    }
};

bool hasAlpha(const WICPixelFormatGUID& format) {
    return IsEqualGUID(format, GUID_WICPixelFormat32bppRGBA) || IsEqualGUID(format, GUID_WICPixelFormat32bppBGRA) ||
           IsEqualGUID(format, GUID_WICPixelFormat32bppPBGRA) || IsEqualGUID(format, GUID_WICPixelFormat32bppPRGBA) ||
           IsEqualGUID(format, GUID_WICPixelFormat64bppRGBA) || IsEqualGUID(format, GUID_WICPixelFormat128bppRGBAFloat);
}

void composite(std::uint8_t* rgb, const std::uint8_t* bgra, int width, int height) {
    const std::size_t count = static_cast<std::size_t>(width) * static_cast<std::size_t>(height);
    for (std::size_t index = 0; index < count; ++index) {
        const int blue = bgra[index * 4];
        const int green = bgra[index * 4 + 1];
        const int red = bgra[index * 4 + 2];
        const int alpha = bgra[index * 4 + 3];
        const int inverse = 255 - alpha;
        rgb[index * 3] = static_cast<std::uint8_t>((red * alpha + 255 * inverse + 127) / 255);
        rgb[index * 3 + 1] = static_cast<std::uint8_t>((green * alpha + 255 * inverse + 127) / 255);
        rgb[index * 3 + 2] = static_cast<std::uint8_t>((blue * alpha + 255 * inverse + 127) / 255);
    }
}

}  // namespace

extern "C" int pickpick_wic_decode_scaled(const std::uint8_t* data, std::size_t size, int maxLongEdge, std::uint8_t** outRgb, int* outWidth, int* outHeight,
                                   int* outAlpha) {
    if (outRgb == nullptr || outWidth == nullptr || outHeight == nullptr) {
        return 1;
    }
    *outRgb = nullptr;
    *outWidth = 0;
    *outHeight = 0;
    if (outAlpha != nullptr) {
        *outAlpha = 0;
    }
    if (data == nullptr || size == 0 || size > 0xffffffffu) {
        return 1;
    }
    ComApartment apartment;
    if (FAILED(apartment.result) && apartment.result != RPC_E_CHANGED_MODE) {
        return 1;
    }
    ComPtr<IWICImagingFactory> factory;
    HRESULT result = CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(factory.out()));
    if (FAILED(result)) {
        return 1;
    }
    ComPtr<IStream> stream;
    stream.pointer = SHCreateMemStream(data, static_cast<UINT>(size));
    if (stream.get() == nullptr) {
        return 1;
    }
    ComPtr<IWICBitmapDecoder> decoder;
    result = factory.get()->CreateDecoderFromStream(stream.get(), nullptr, WICDecodeMetadataCacheOnLoad, decoder.out());
    if (result == WINCODEC_ERR_COMPONENTNOTFOUND) {
        return 2;
    }
    if (FAILED(result)) {
        return 1;
    }
    ComPtr<IWICBitmapFrameDecode> frame;
    result = decoder.get()->GetFrame(0, frame.out());
    if (FAILED(result)) {
        return 1;
    }
    UINT width = 0;
    UINT height = 0;
    result = frame.get()->GetSize(&width, &height);
    if (FAILED(result) || width == 0 || height == 0 || width > 20000 || height > 20000) {
        return 1;
    }
    if (static_cast<std::uint64_t>(width) * height * 12 + size * 2 > (1280ull << 20)) {
        return 3;
    }
    WICPixelFormatGUID sourceFormat = {};
    frame.get()->GetPixelFormat(&sourceFormat);
    ComPtr<IWICFormatConverter> converter;
    result = factory.get()->CreateFormatConverter(converter.out());
    if (FAILED(result)) {
        return 1;
    }
    result = converter.get()->Initialize(frame.get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0.0,
                                         WICBitmapPaletteTypeCustom);
    if (FAILED(result)) {
        return 1;
    }
    ComPtr<IWICBitmapScaler> scaler;
    IWICBitmapSource* source = converter.get();
    const UINT longest = width > height ? width : height;
    if (maxLongEdge > 0 && longest > static_cast<UINT>(maxLongEdge)) {
        width = static_cast<UINT>((static_cast<std::uint64_t>(width) * maxLongEdge + longest / 2) / longest);
        height = static_cast<UINT>((static_cast<std::uint64_t>(height) * maxLongEdge + longest / 2) / longest);
        if (width == 0) width = 1;
        if (height == 0) height = 1;
        result = factory.get()->CreateBitmapScaler(scaler.out());
        if (FAILED(result)) return 1;
        result = scaler.get()->Initialize(source, width, height, WICBitmapInterpolationModeFant);
        if (FAILED(result)) return 1;
        source = scaler.get();
    }
    const std::size_t pixels = static_cast<std::size_t>(width) * static_cast<std::size_t>(height);
    std::uint8_t* bgra = nullptr;
    try {
        bgra = new std::uint8_t[pixels * 4];
    } catch (const std::bad_alloc&) {
        return 1;
    }
    result = source->CopyPixels(nullptr, width * 4, static_cast<UINT>(pixels * 4), bgra);
    if (FAILED(result)) {
        delete[] bgra;
        return 1;
    }
    std::uint8_t* rgb = static_cast<std::uint8_t*>(std::malloc(pixels * 3));
    if (rgb == nullptr) {
        delete[] bgra;
        return 1;
    }
    composite(rgb, bgra, static_cast<int>(width), static_cast<int>(height));
    delete[] bgra;
    *outRgb = rgb;
    *outWidth = static_cast<int>(width);
    *outHeight = static_cast<int>(height);
    if (outAlpha != nullptr) {
        *outAlpha = hasAlpha(sourceFormat) ? 1 : 0;
    }
    return 0;
}

extern "C" int pickpick_wic_decode(const std::uint8_t* data, std::size_t size, std::uint8_t** outRgb, int* outWidth, int* outHeight,
                                   int* outAlpha) {
    return pickpick_wic_decode_scaled(data, size, 0, outRgb, outWidth, outHeight, outAlpha);
}

extern "C" void pickpick_wic_free(std::uint8_t* rgb) { std::free(rgb); }

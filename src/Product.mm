/************************************************************************
 *
 *  MVista - Product Descriptors
 *
 *  FILE:      Product.mm
 *
 *  PURPOSE:   The three descriptors and the rules derived from them. The
 *             bundle-specific choice is in CurrentProduct.mm, so this file
 *             and the rest of the core are compiled once. Plain C++.
 *
 *  Update:    2026.11 MVista, MacIPV and MacVMP from one code base
 *
 ************************************************************************/

#include "Product.h"
#include "ProductNames.h"

namespace mvista {
namespace {
// MVista keeps the identity it had before the split: settings in ~/.mvista.
const Product Products[] = {
    {ProductId::MVista, MVISTA_NAME_0, MVISTA_DESCRIPTION_0, ".mvista", "",
     MVISTA_IMAGES_0 != 0, MVISTA_VIDEOS_0 != 0},
    {ProductId::MacIPV, MVISTA_NAME_1, MVISTA_DESCRIPTION_1, ".macipv",
     "MacIPV opens images only. Open videos with MacVMP or MVista.", MVISTA_IMAGES_1 != 0, MVISTA_VIDEOS_1 != 0},
    {ProductId::MacVMP, MVISTA_NAME_2, MVISTA_DESCRIPTION_2, ".macvmp",
     "MacVMP plays videos only. Open images with MacIPV or MVista.", MVISTA_IMAGES_2 != 0, MVISTA_VIDEOS_2 != 0},
};
} // namespace

const Product& Product::byId(ProductId productId) { return Products[static_cast<int>(productId)]; }

bool Product::supports(MediaKind kind) const { return kind == MediaKind::Image ? images : videos; }

MediaKind Product::accept(MediaKind kind) const { return supports(kind) ? kind : defaultKind(); }

std::vector<std::string> Product::extensions() const
{
    std::vector<std::string> result;
    if (images) result = acceptedExtensions(MediaKind::Image);
    if (videos) {
        const auto accepted = acceptedExtensions(MediaKind::Video);
        result.insert(result.end(), accepted.begin(), accepted.end());
    }
    return result;
}

std::filesystem::path Product::settingsDirectory(const std::filesystem::path& home) const { return home / settingsFolder; }

std::string Product::title(const std::optional<std::string>& file) const
{
    return file ? std::filesystem::path(*file).filename().string() + " - " + name : std::string(name);
}

std::string Product::refusal(const std::string& path) const
{
    const auto kind = mediaKind(path);
    const bool refused = kind && !supports(*kind);
    return refused ? otherKindMessage : "";
}

void Product::normalize(ViewerSettings& settings) const
{
    settings.kind = accept(settings.kind);
    const bool otherKind = settings.lastFile && !refusal(*settings.lastFile).empty();
    if (otherKind) {
        settings.lastFile.reset();
        settings.lastFolder.reset();
        settings.position = 0;
    }
}
} // namespace mvista

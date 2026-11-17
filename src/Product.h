/************************************************************************
 *
 *  MVista - Product Descriptors
 *
 *  FILE:      Product.h
 *
 *  PURPOSE:   One code base builds three app bundles: MVista (images and
 *             videos), MacIPV (images only) and MacVMP (videos only), the
 *             macOS counterparts of WVista, WinIPV and WinVMP. Everything
 *             that tells them apart at run time - name, settings folder and
 *             the media kinds they accept - lives in a Product descriptor.
 *             Each bundle links one definition of Product::current()
 *             (CurrentProduct.mm, compiled with its MVISTA_PRODUCT); the
 *             tests use Product::byId.
 *
 *  Update:    2026.11 MVista, MacIPV and MacVMP from one code base
 *
 ************************************************************************/

#pragma once
#include "Settings.h"
#include <filesystem>
#include <optional>
#include <string>
#include <vector>

namespace mvista {
enum class ProductId { MVista = 0, MacIPV, MacVMP };

struct Product {
    ProductId productId;
    const char* name;             // Menus, window titles and alerts.
    const char* description;      // About panel subtitle.
    const char* settingsFolder;   // Below the home folder.
    const char* otherKindMessage; // Why a file of the unsupported kind is refused.
    bool images;
    bool videos;

    static const Product& byId(ProductId productId);
    // The product this bundle was built as.
    static const Product& current();

    bool supports(MediaKind kind) const;
    // Only MVista shows the Images / Videos switch.
    bool bothKinds() const { return images && videos; }
    MediaKind defaultKind() const { return images ? MediaKind::Image : MediaKind::Video; }
    // kind when this product shows it, otherwise its default kind.
    MediaKind accept(MediaKind kind) const;
    // The extensions offered by the Open panel, with their leading dots (the detected lists, see FormatProbe.h).
    std::vector<std::string> extensions() const;
    std::filesystem::path settingsDirectory(const std::filesystem::path& home) const;
    // "photo.jpg - MacIPV", or the product name without a file.
    std::string title(const std::optional<std::string>& file) const;
    // Empty when path may be opened; otherwise the message to show. Folders and unknown extensions are left to the
    // normal checks.
    std::string refusal(const std::string& path) const;
    // Settings copied from another product (or edited by hand) may name the other kind.
    void normalize(ViewerSettings& settings) const;
};
} // namespace mvista

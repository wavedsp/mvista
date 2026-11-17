/************************************************************************
 *
 *  MVista - Current Product
 *
 *  FILE:      CurrentProduct.mm
 *
 *  PURPOSE:   The only source compiled per app bundle besides main.mm:
 *             CMake builds it with MVISTA_PRODUCT set to the product that
 *             bundle is.
 *
 *  Update:    2026.11 MVista, MacIPV and MacVMP from one code base
 *
 ************************************************************************/

#include "Product.h"
#include "ProductNames.h"

#ifndef MVISTA_PRODUCT
#error MVISTA_PRODUCT must be defined by the build (0 MVista, 1 MacIPV, 2 MacVMP).
#endif

namespace mvista {
const Product& Product::current() { return byId(static_cast<ProductId>(MVISTA_PRODUCT)); }
} // namespace mvista

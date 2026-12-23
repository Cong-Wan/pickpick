// version: 1.0
// author: wilbur
// decription: 扫描文件夹、配对 JPG 与 RAW、读取拍摄时间

#pragma once

#include <string>
#include <vector>

#include "similarityCore/photoAsset.h"

namespace pickpick::eval {

struct scanOptions {
    // 计算每个文件的 SHA-256，用于逐字节确认相同
    bool digest = false;
};

struct scanResult {
    std::vector<pickpick::similarity::photoAsset> photos;
    std::vector<std::string> warnings;
};

// 扫描文件夹的顶层文件。同一文件名的 JPG 与 RAW 合并为一张逻辑照片，photoId 为不含扩展名的文件名。
// 无法读取的文件计入 warnings。
scanResult scanFolder(const std::string& folderPath, const scanOptions& options);

}  // namespace pickpick::eval

// version: 1.0
// author: wilbur
// decription: coreDefault 与候选检索模式

//! 正式分析配置。产品默认是 `coreDefault`：特征 8、照片对 6、hybrid。
//!
//! `analysisConfig` 结构体自己的 0 线程和 `full` 不是产品默认，这里不暴露成默认值。

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RetrievalMode {
    Full,
    TimeLayout,
    Hybrid,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AnalysisConfig {
    pub feature_threads: u32,
    pub pair_threads: u32,
    pub retrieval: RetrievalMode,
}

pub fn core_default() -> AnalysisConfig {
    AnalysisConfig {
        feature_threads: 8,
        pair_threads: 6,
        retrieval: RetrievalMode::Hybrid,
    }
}

/// `None` 表示环境变量缺省，结果是 hybrid。其它无法识别的字符串返回错误码 2。
pub fn parse_candidate_mode(value: Option<&str>) -> Result<RetrievalMode, u8> {
    match value {
        None => Ok(RetrievalMode::Hybrid),
        Some("full") => Ok(RetrievalMode::Full),
        Some("timeLayout") => Ok(RetrievalMode::TimeLayout),
        Some("hybrid") => Ok(RetrievalMode::Hybrid),
        Some(_) => Err(2),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn product_default_is_eight_six_hybrid() {
        let config = core_default();
        assert_eq!(config.feature_threads, 8);
        assert_eq!(config.pair_threads, 6);
        assert_eq!(config.retrieval, RetrievalMode::Hybrid);
        assert_ne!(config.feature_threads, 0);
        assert_ne!(config.pair_threads, 0);
        assert_ne!(config.retrieval, RetrievalMode::Full);

        assert_eq!(parse_candidate_mode(None).unwrap(), RetrievalMode::Hybrid);
        assert_eq!(parse_candidate_mode(Some("full")).unwrap(), RetrievalMode::Full);
        assert_eq!(
            parse_candidate_mode(Some("timeLayout")).unwrap(),
            RetrievalMode::TimeLayout
        );
        assert_eq!(parse_candidate_mode(Some("hybrid")).unwrap(), RetrievalMode::Hybrid);
        assert_eq!(parse_candidate_mode(Some("cpu")).unwrap_err(), 2);
        assert_eq!(parse_candidate_mode(Some("")).unwrap_err(), 2);
        assert_eq!(parse_candidate_mode(Some("FULL")).unwrap_err(), 2);
        assert_eq!(parse_candidate_mode(Some("Hybrid")).unwrap_err(), 2);
    }
}

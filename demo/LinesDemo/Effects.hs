{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE TypeApplications #-}

module LinesDemo.Effects (effects) where

import Framework.SDK (EffectSpec(..), EffectTyping(..), EffectKind(StreamKind, ScopedKind), Asset(..), raw, requests, requires, streams)
import LinesDemo.Types

-- 一个会结束的 Stream：逐行读取文本文件，读到末尾时 handler 调用 streamEnd。
-- 输入文件是 InputSession 的资源：没有开启参数，只开启一次，在生产会话的各步骤间保持。
-- LineFeed 每次取得一行原始文本；挂在它下面的 LineParser 把它解析成持续资产 TextLine。
-- PrintLine 以 TextLine 的新交付驱动；Report 排在 lifelong 之后，来源结束、交付处理完才执行。
-- TextCounter 在消费 workflow 中每来一行以 x:xs 读取 TextLine 统计一次，CountParser 沿用这次输出发布 RunningTotal。
-- ShowTotal 订阅统计资产，不再独立执行一遍 TextCounter；Report 读它结束时的最新一条。
effects :: [EffectSpec]
effects =
  [ EffectSpec
      { name = "Announce"
      , typing = Excu { handler = Just "announce" }
      , input = "Root"
      , demands = []
      }
  , EffectSpec
      { name = "InputResource"
      , typing = Context { asset = Asset @InputFile "OpenedInput", parser = Just "acquireInput", require = True, stream = False }
      , input = "Root"
      , demands = []
      }
  , EffectSpec
      { name = "InputSession"
      , typing = Scoped { open = Just "openInput", close = Just "closeInput" }
      , input = "Root"
      , demands = [requests "OpenedInput", requires "OpenedInput"]
      }
  , EffectSpec
      { name = "LineFeed"
      , typing = Stream { handler = Just "nextLine" }
      , input = "InputSession"
      , demands = [requires "OpenedInput"]
      }
  , EffectSpec
      { name = "TraceLine"
      , typing = Middleware { handler = Just "traceLine", intercept = [StreamKind, ScopedKind] }
      , input = "None"
      , demands = []
      }
  , EffectSpec
      { name = "LineParser"
      , typing = Context { asset = Asset @Line "TextLine", parser = Just "parseLine", require = True, stream = True }
      , input = "LineFeed"
      , demands = []
      }
  , EffectSpec
      { name = "PrintLine"
      , typing = Excu { handler = Just "printLine" }
      , input = "Root"
      , demands = [streams "TextLine"]
      }
  , EffectSpec
      { name = "TextCounter"
      , typing = raw @Int Excu { handler = Just "countText" }
      , input = "Root"
      , demands = [streams "TextLine"]
      }
  , EffectSpec
      { name = "CountParser"
      , typing = Context { asset = Asset @Total "RunningTotal", parser = Just "parseTotal", require = True, stream = True }
      , input = "TextCounter"
      , demands = []
      }
  , EffectSpec
      { name = "ShowTotal"
      , typing = Excu { handler = Just "showTotal" }
      , input = "Root"
      , demands = [streams "RunningTotal"]
      }
  , EffectSpec
      { name = "Report"
      , typing = Excu { handler = Just "report" }
      , input = "Root"
      , demands = [requires "RunningTotal"]
      }
  ]

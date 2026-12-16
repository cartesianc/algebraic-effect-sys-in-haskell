{-# OPTIONS_GHC -fexpose-all-unfoldings -fspecialise-aggressively #-}
{-# LANGUAGE DuplicateRecordFields #-}

-- 手写业务的公共入口（源语言）：注册声明、handler 能力（require、stream、rawinput、rawoutput、rawemit、raise、streamEnd、endStream）、故障读取与 workflow 组合。
-- 业务 main 使用本程序 Generated.Program 的 interpreter；生成包装和执行装配使用 Framework.Generated，
-- 不在这里暴露存储、scope 控制对象或裸运行入口。
module Framework.SDK
  ( Reads(..), Streams(..), Flow(..), Raw(..), RawOut, Emits(..), RawOutputs(..), Raises(..), StreamEnds(..), EndsStream(..), Hooks(..), Operation(..)
  , EffectTyping(..), raw, EffectKind(..), allEffects, EffectSpec(..), Asset(..), Handles(..)
  , Demand(..), Access(..), requests, requires, streams
  , Output(..), Failure(..), ErrorReport(..), caughtFailure
  , ContextFault(..), ScopeFault(..)
  , AST, EffectNode, node, chain, parallel, alternative, lifelong, HangingTree, MiddlewareMount, hanging, middleware
  ) where

import Framework.Language.AST (AST, EffectNode, node, chain, parallel, alternative, lifelong, HangingTree, MiddlewareMount, hanging, middleware)
import Framework.Language.Handler (Reads(..), Streams(..), Flow(..), Raw(..), RawOut, Emits(..), RawOutputs(..), Raises(..), StreamEnds(..), EndsStream(..), Hooks(..), Operation(..), Output(..), Failure(..), ErrorReport(..))
import Framework.Language.Registration
  ( EffectTyping(..), raw, EffectKind(..), allEffects, EffectSpec(..), Asset(..), Handles(..), Demand(..), Access(..)
  , requests, requires, streams )
import Framework.Runtime.Protocol (ErrorStore(caughtFailure), ContextFault(..), ScopeFault(..))

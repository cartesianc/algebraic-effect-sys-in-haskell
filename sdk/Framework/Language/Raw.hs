{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleInstances #-}

-- Raw 只跨越原始输入输出边界。生成期选定元素类型，异构缓存和交付端口按整批保存。
module Framework.Language.Raw
  ( RawType(..), rawName, Primitive(..), Batch(..), unpack ) where

import Control.DeepSeq (NFData)
import GHC.Generics (Generic)

data RawType = RawString | RawInt | RawInteger | RawDouble | RawBool
  deriving (Eq, Ord, Show, Read, Generic, NFData, Enum, Bounded)

rawName :: RawType -> String
rawName RawString = "String"
rawName RawInt = "Int"
rawName RawInteger = "Integer"
rawName RawDouble = "Double"
rawName RawBool = "Bool"

-- 一次交付只有一个标签。Published 单独标记 Context 已发布，与空列表不同。
data Batch = Strings [String] | Ints [Int] | Integers [Integer] | Doubles [Double] | Bools [Bool] | Published

class Show a => Primitive a where
  rawType :: proxy a -> RawType
  pack :: [a] -> Batch
  project :: Batch -> Maybe [a]
  -- Middleware 的文本观察接口只在观察者需要时求值。
  rawText :: a -> String
  rawText = show

instance Primitive String where
  rawType _ = RawString
  pack = Strings
  project (Strings xs) = Just xs
  project _ = Nothing
  rawText = id

instance Primitive Int where
  rawType _ = RawInt
  pack = Ints
  project (Ints xs) = Just xs
  project _ = Nothing

instance Primitive Integer where
  rawType _ = RawInteger
  pack = Integers
  project (Integers xs) = Just xs
  project _ = Nothing

instance Primitive Double where
  rawType _ = RawDouble
  pack = Doubles
  project (Doubles xs) = Just xs
  project _ = Nothing

instance Primitive Bool where
  rawType _ = RawBool
  pack = Bools
  project (Bools xs) = Just xs
  project _ = Nothing

-- 交付时只拆外层标签，避免延迟的 project 连同整批数据被消费方保留。
{-# INLINE unpack #-}
unpack :: (Primitive a, Applicative m) => Batch -> m [a]
unpack batch = case project batch of
  Just xs -> pure xs
  Nothing -> error "Internal error: raw batch does not match its generated binding"

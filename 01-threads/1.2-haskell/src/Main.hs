{-# LANGUAGE BangPatterns #-}
{-# OPTIONS_GHC -O2 #-}

-- | arrstat: longest run of equal values in an integer array.  Blocks are
-- processed in lightweight threads (forkIO); summaries travel through MVars
-- and are merged in order, joining runs that cross block boundaries.
module Main (main) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, evaluate, try)
import Control.Monad (forM_, mapM)
import Data.List (foldl', mapAccumL)
import GHC.Clock (getMonotonicTime)
import System.Environment (getArgs)
import System.Exit (ExitCode (ExitFailure), exitWith)
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)
import Text.Read (readMaybe)

data Series = Series { serVal, serLen, serStart :: !Int } deriving (Eq, Show)

data Block = Block
  { blkBest :: !(Maybe Series)
  , blkPrefix, blkPrefixVal, blkSuffix, blkSuffixVal, blkStart, blkLen :: !Int
  }

-- | Strict accumulator of the single left-to-right pass over a block.
data Acc = Acc
  { accBest :: !Series
  , accCurVal, accCurLen, accCurStart, accPrefixLen, accPrefixVal, accIndex :: !Int
  }

-- | Best run so far plus the run ending at the right edge of the prefix.
data State = State
  { stBest :: !(Maybe Series)
  , stTailVal, stTailLen, stTailStart :: !Int
  }

-- The series with the smaller start index wins when lengths are equal.
better :: Series -> Series -> Series
better a b
  | serLen b /= serLen a = if serLen b > serLen a then b else a
  | serStart b < serStart a = b
  | otherwise = a

maxSeries :: Maybe Series -> Maybe Series -> Maybe Series
maxSeries Nothing ys = ys
maxSeries xs Nothing = xs
maxSeries (Just a) (Just b) = Just (better a b)
stepAcc :: Int -> Acc -> Int -> Acc
stepAcc base acc x
  | x == accCurVal acc =
      acc { accCurLen = accCurLen acc + 1
          , accPrefixLen = pfx
          , accIndex = accIndex acc + 1
          }
  | otherwise =
      Acc { accBest = better (accBest acc)
                             (Series (accCurVal acc) (accCurLen acc) (accCurStart acc))
          , accCurVal = x
          , accCurLen = 1
          , accCurStart = accIndex acc
          , accPrefixLen = accPrefixLen acc
          , accPrefixVal = accPrefixVal acc
          , accIndex = accIndex acc + 1
          }
  where
    pfx | accPrefixLen acc == accIndex acc - base && x == accPrefixVal acc
        = accPrefixLen acc + 1
        | otherwise = accPrefixLen acc

-- | One strict pass over a block starting at absolute index @base@.
blockStats :: Int -> [Int] -> Block
blockStats base [] = Block Nothing 0 0 0 0 base 0
blockStats base (x0 : rest) =
  let acc0 = Acc (Series x0 1 base) x0 1 base 1 x0 (base + 1)
      fin = foldl' (stepAcc base) acc0 rest
  in Block { blkBest = Just (better (accBest fin)
                             (Series (accCurVal fin) (accCurLen fin) (accCurStart fin)))
           , blkPrefix = accPrefixLen fin
           , blkPrefixVal = x0
           , blkSuffix = accCurLen fin
           , blkSuffixVal = accCurVal fin
           , blkStart = base
           , blkLen = accIndex fin - base
           }

emptyState :: State
emptyState = State Nothing 0 0 0
-- | Append a block summary; a run crossing the boundary is a new candidate.
mergeBlock :: State -> Block -> State
mergeBlock st blk
  | blkLen blk == 0 = st
  | stTailLen st == 0 =
      State (blkBest blk) (blkSuffixVal blk) (blkSuffix blk)
            (blkStart blk + blkLen blk - blkSuffix blk)
  | otherwise =
      let joined = stTailVal st == blkPrefixVal blk
          best0 = maxSeries (stBest st) (blkBest blk)
          best1 = if joined
                    then maxSeries best0
                           (Just (Series (stTailVal st)
                                         (stTailLen st + blkPrefix blk)
                                         (stTailStart st)))
                    else best0
          grow = joined && blkPrefix blk == blkLen blk
          nextVal = if grow then stTailVal st else blkSuffixVal blk
          nextLen = if grow then stTailLen st + blkLen blk else blkSuffix blk
          nextStart = if grow
                        then stTailStart st
                        else blkStart blk + blkLen blk - blkSuffix blk
      in State best1 nextVal nextLen nextStart

-- | Cut the array into at most @k@ contiguous blocks of nearly equal size.
splitBlocks :: [Int] -> Int -> [(Int, [Int])]
splitBlocks xs k
  | null xs = []
  | otherwise = snd (mapAccumL step (0, xs) sizes)
  where
    n = length xs
    k' = max 1 (min k n)
    q = n `div` k'
    r = n `mod` k'
    sizes = replicate r (q + 1) ++ replicate (k' - r) q
    step (off, rest) size =
      let (chunk, rest') = splitAt size rest
      in ((off + size, rest'), (off, chunk))

-- | One forkIO thread per block; summaries are collected in block order.
parallelBest :: [Int] -> Int -> IO (Maybe Series)
parallelBest xs k =
  case splitBlocks xs k of
    [] -> return Nothing
    chunks -> do
      vars <- mapM spawn chunks
      blocks <- mapM takeMVar vars
      return (stBest (foldl' mergeBlock emptyState blocks))
  where
    spawn (off, chunk) = do
      mv <- newEmptyMVar
      _ <- forkIO $ do
        let !b = blockStats off chunk
        putMVar mv b
      return mv

data Source = FromFile FilePath | FromGen Int Int

-- | Deterministic pseudo-random array with values in @0..9@.
generate :: Int -> Int -> [Int]
generate n seed = take (max 0 n) (map value (iterate next seed))
  where
    next s = (s * 1103515245 + 12345) `mod` 2147483648
    value s = (next s `div` 65536) `mod` 10
readNumbers :: FilePath -> IO (Either String [Int])
readNumbers path = do
  result <- try (loadNumbers path) :: IO (Either IOException (Either String [Int]))
  return (either (Left . show) id result)

loadNumbers :: FilePath -> IO (Either String [Int])
loadNumbers path = do
  content <- readFile path
  _ <- evaluate (length content)          -- force the file read here
  evaluate (parseNumbers path content)

-- | One integer per line (whitespace-separated columns also work).
parseNumbers :: FilePath -> String -> Either String [Int]
parseNumbers path content =
  fmap reverse (foldl' step (Right []) (zip [(1 :: Int) ..] (lines content)))
  where
    step (Left err) _ = Left err
    step (Right acc) (ln, line) =
      case (traverse readMaybe (words line) :: Maybe [Int]) of
        Nothing -> Left (path ++ ":" ++ show ln ++ ": expected integers")
        Just vs -> Right (reverse vs ++ acc)

usageLine :: String
usageLine = "usage: arrstat <file> <threads> | arrstat --gen <N> <seed> [threads]"
parseInt :: String -> String -> Either String Int
parseInt name s = case (readMaybe s :: Maybe Int) of
  Just v -> Right v
  Nothing -> Left (name ++ " must be an integer, got " ++ show s)
parseThreads :: String -> Either String Int
parseThreads s = do
  t <- parseInt "threads" s
  if t > 0 then return t else Left "threads must be a positive integer"

parseArgs :: [String] -> Either String (Source, Int)
parseArgs ["--gen", nStr, seedStr, tStr] = genOptions nStr seedStr (Just tStr)
parseArgs ["--gen", nStr, seedStr] = genOptions nStr seedStr Nothing
parseArgs [file, tStr] = do
  t <- parseThreads tStr
  return (FromFile file, t)
parseArgs _ = Left "invalid arguments"
genOptions :: String -> String -> Maybe String -> Either String (Source, Int)
genOptions nStr seedStr maybeThreads = do
  n <- parseInt "N" nStr
  seed <- parseInt "seed" seedStr
  t <- maybe (return 4) parseThreads maybeThreads
  if n < 0 then Left "N must be non-negative" else return ()
  return (FromGen n seed, t)

renderSeries :: Maybe Series -> String
renderSeries Nothing = "none"
renderSeries (Just s) =
  printf "value=%d length=%d start=%d" (serVal s) (serLen s) (serStart s)
matchWord :: Maybe Series -> Maybe Series -> String
matchWord a b = if a == b then "yes" else "no"
timedRun :: [Int] -> Int -> IO (Int, Double)
timedRun xs t = do
  t0 <- getMonotonicTime
  _ <- parallelBest xs t
  t1 <- getMonotonicTime
  return (t, t1 - t0)
run :: (Source, Int) -> IO ()
run (source, requested) = do
  loaded <- case source of
    FromFile path -> readNumbers path
    FromGen n seed -> return (Right (generate n seed))
  case loaded of
    Left err -> do
      hPutStrLn stderr ("arrstat: " ++ err)
      exitWith (ExitFailure 1)
    Right xs0 -> do
      _ <- evaluate (sum xs0)                -- force the input before timing
      let xs = xs0
          n = length xs
      parBest <- parallelBest xs requested
      let seqBest = blkBest (blockStats 0 xs)
      printf "n=%d threads=%d\n" n requested
      putStrLn ("best: " ++ renderSeries parBest)
      printf "sequential: %s match=%s\n"
             (renderSeries seqBest) (matchWord parBest seqBest)
      results <- mapM (timedRun xs) [1, 2, 4, 8]
      let baseTime = case results of
                       ((_, dt) : _) -> dt
                       [] -> 0
      forM_ results $ \(t, dt) -> do
        let !speedup = if baseTime <= 0 || dt <= 0 then 1.0 else baseTime / dt
        printf "threads=%d time=%.2fs speedup=%.2f\n" t dt speedup

main :: IO ()
main = do
  args <- getArgs
  case parseArgs args of
    Left msg -> do
      hPutStrLn stderr ("arrstat: " ++ msg)
      hPutStrLn stderr usageLine
      exitWith (ExitFailure 2)
    Right parsed -> run parsed
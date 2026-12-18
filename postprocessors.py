import os
import shutil
import subprocess
import sys
import tempfile
import yaml
from dotenv import load_dotenv
from yt_dlp import postprocessor
from typing import Tuple, List, Dict
from logger_setup import setup_logger

# Initialize logger
logger = setup_logger("OrpheusPP")

# load environment variables from project root
load_dotenv(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".env"))


class BeetsPostProcessor(postprocessor.PostProcessor):
    def run(self, information: Dict) -> Tuple[List, Dict]:
        self.library_path = os.environ.get("LIBRARY_PATH", "./downloads")
        track_path = os.path.join(self.library_path, f"{information.get('id')}.mp3")

        if not os.path.exists(track_path):
            logger.warning(f"Track file not found for beets: {track_path}")
            return [], information

        logger.info(f"Running beets post-processor for: {track_path}")

        # Define beets config
        beets_config = {
            "import": {
                "autotag": True,
                "copy": False,
                "write": True,
                "quiet": True,
                "incremental": False,
            },
            "plugins": ["musicbrainz", "lastgenre"],
            "lastgenre": {
                "auto": True,
                "canonical": True,
                "count": 2,
            },
        }

        # Create a temporary config file
        with tempfile.NamedTemporaryFile(
            mode="w", suffix=".yaml", delete=False
        ) as temp_config:
            yaml.dump(beets_config, temp_config)
            temp_config_path = temp_config.name

        try:
            # Run beets import
            # We use --quiet and --noincremental to ensure it doesn't prompt for input
            beet_path = os.environ.get("BEETS_PATH") or "beet"
            if beet_path == "beet" and shutil.which("beet") is None:
                sibling_beet = os.path.join(os.path.dirname(sys.executable), "beet")
                if os.path.exists(sibling_beet):
                    beet_path = sibling_beet
            cmd = [
                beet_path,
                "-c",
                temp_config_path,
                "import",
                "-q",
                "-s",  # Treat as a single track (singleton)
                track_path,
            ]
            
            logger.debug(f"Executing: {' '.join(cmd)}")
            result = subprocess.run(
                cmd, capture_output=True, text=True, check=False
            )

            if result.returncode != 0:
                logger.error(f"Beets error for {track_path}: {result.stderr}")
            else:
                logger.info(f"Beets processing completed for {track_path}")

        except Exception as e:
            logger.error(f"Failed to run beets for {track_path}: {str(e)}")
        finally:
            # Clean up temporary config file
            if os.path.exists(temp_config_path):
                os.remove(temp_config_path)

        return [], information
